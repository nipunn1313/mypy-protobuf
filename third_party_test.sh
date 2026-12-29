#!/bin/bash
# Test mypy-protobuf against real-world open source proto/gRPC projects.
#
# For each project this script clones a pinned revision, regenerates Python
# and mypy stubs with a single protoc invocation (no post-processing), runs
# mypy --strict on the generated stubs, and type-checks a small consumer
# snippet against the generated stubs. A negative consumer snippet (wrong
# request type) must fail with an arg-type error.
#
# Prerequisites: git, protoc-gen-mypy and protoc-gen-mypy_grpc on PATH
# (pip install -e .), grpcio-tools, mypy, and the typeshed stubs for
# protobuf and grpcio (see test_requirements.txt and mypy_requirements.txt).
#
# Environment:
#   PROTOC                  protoc binary to use. Default: protoc on PATH,
#                           or "python -m grpc_tools.protoc" if protoc is
#                           not found (run_test.sh passes its downloaded
#                           protoc here).
#   PYTHON                  Python for grpc_tools.protoc. Default: python3.
#   MYPY                    mypy executable. Default: mypy on PATH.
#   MYPY_EXTRA_ARGS         Extra word-split arguments for mypy, e.g.
#                           "--python-executable=/path/to/venv/bin/python"
#                           when the typeshed stubs live in another venv
#                           (run_test.sh passes this).
#   THIRD_PARTY_PROJECTS    Space-separated subset of projects to run.
#                           Default: "grpc-proto weaviate opentelemetry-proto".
#   THIRD_PARTY_DIR         Scratch directory for clones and generated code.
#                           Default: third_party_projects (gitignored).
#   KEEP_THIRD_PARTY        If 1, keep THIRD_PARTY_DIR after the run so the
#                           generated stubs can be inspected.
set -euo pipefail

# Pinned revisions. Bump deliberately: re-run ./third_party_test.sh and
# confirm the full run passes before committing a bump.
GRPC_PROTO_REF=a0515b76877ff1298b0f430198043705a216541d
WEAVIATE_REF=61bce215508628708407b79e6e7358c02aa3ecde
OPENTELEMETRY_PROTO_REF=b80501798339bf5cf4cb49c0027ee8d6bb03eae0

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$script_dir"

THIRD_PARTY_DIR="${THIRD_PARTY_DIR:-third_party_projects}"
KEEP_THIRD_PARTY="${KEEP_THIRD_PARTY:-0}"
PYTHON="${PYTHON:-python3}"
MYPY="${MYPY:-mypy}"

cleanup() {
    if [[ "$KEEP_THIRD_PARTY" != "1" ]]; then
        rm -rf "$THIRD_PARTY_DIR"
    else
        echo "[third_party] Keeping $THIRD_PARTY_DIR (KEEP_THIRD_PARTY=1)"
    fi
}
trap cleanup EXIT

if [[ -n "${PROTOC:-}" ]]; then
    protoc_cmd=("$PROTOC")
elif command -v protoc >/dev/null 2>&1; then
    protoc_cmd=(protoc)
else
    protoc_cmd=("$PYTHON" -m grpc_tools.protoc)
fi

for tool in git protoc-gen-mypy protoc-gen-mypy_grpc "$MYPY"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "[third_party] error: $tool not found on PATH." >&2
        echo "[third_party] Install prerequisites: pip install -e . -r test_requirements.txt -r mypy_requirements.txt" >&2
        exit 1
    fi
done

clone_pinned() {
    local url="$1" dest="$2" ref="$3"
    echo "[third_party] Cloning $url at $ref"
    rm -rf "$dest"
    git clone -q "$url" "$dest"
    git -C "$dest" checkout -q "$ref"
}

# Weaviate is a large repository, so sparse-checkout only cluster/proto.
clone_weaviate() {
    local dest="$1" ref="$2"
    echo "[third_party] Cloning https://github.com/weaviate/weaviate.git at $ref (sparse: cluster/proto)"
    rm -rf "$dest"
    git clone -q --filter=blob:none --no-checkout https://github.com/weaviate/weaviate.git "$dest"
    git -C "$dest" sparse-checkout init --cone
    git -C "$dest" sparse-checkout set cluster/proto
    git -C "$dest" checkout -q "$ref"
}

mypy_extra_args=()
if [[ -n "${MYPY_EXTRA_ARGS:-}" ]]; then
    read -ra mypy_extra_args <<<"$MYPY_EXTRA_ARGS"
fi

run_mypy() {
    local out="$1"
    shift
    MYPYPATH="$out${MYPYPATH:+:$MYPYPATH}" "$MYPY" \
        ${mypy_extra_args[@]+"${mypy_extra_args[@]}"} \
        --strict --report-deprecated-as-note --no-incremental "$@"
}

check_generated() {
    local out="$1"
    echo "[third_party] Running mypy --strict on generated stubs in $out"
    run_mypy "$out" --explicit-package-bases "$out"
}

check_consumer() {
    local out="$1" consumer="$2"
    echo "[third_party] Checking consumer snippet $consumer"
    run_mypy "$out" "$consumer"
}

# The negative snippet passes a request of the wrong message type. It must
# fail, and the failure must be an arg-type error, proving the generated
# stub actually types the RPC request.
check_negative_consumer() {
    local out="$1" consumer="$2" log_file="$3"
    echo "[third_party] Checking negative consumer snippet $consumer (must fail)"
    if run_mypy "$out" "$consumer" >"$log_file" 2>&1; then
        echo "[third_party] error: negative consumer $consumer unexpectedly passed mypy" >&2
        cat "$log_file" >&2
        return 1
    fi
    if ! grep -q "arg-type" "$log_file"; then
        echo "[third_party] error: negative consumer $consumer failed without an arg-type error" >&2
        cat "$log_file" >&2
        return 1
    fi
    echo "[third_party] Negative consumer correctly rejected with arg-type"
}

test_grpc_proto() {
    local dest="$THIRD_PARTY_DIR/grpc-proto"
    local out="$THIRD_PARTY_DIR/out/grpc-proto"
    local consumer_dir="$THIRD_PARTY_DIR/consumer"
    clone_pinned https://github.com/grpc/grpc-proto.git "$dest" "$GRPC_PROTO_REF"
    mkdir -p "$out" "$consumer_dir"
    echo "[third_party] Generating grpc-proto stubs"
    # service_config.proto imports google/rpc/code.proto from googleapis,
    # which is outside this repo, so it is the only excluded file.
    find "$dest/grpc" -name "*.proto" \
        ! -path "*/service_config/service_config.proto" \
        -print0 | xargs -0 "${protoc_cmd[@]}" \
        --proto_path="$dest" \
        --mypy_out="$out" --mypy_grpc_out="$out" --python_out="$out"
    check_generated "$out"

    cat >"$consumer_dir/grpc_proto_consumer.py" <<'PY'
import typing

import grpc
from grpc.testing import messages_pb2
from grpc.testing import test_pb2_grpc


def use_stub(stub: test_pb2_grpc.TestServiceStub) -> messages_pb2.SimpleResponse:
    response = stub.UnaryCall(messages_pb2.SimpleRequest())
    typing.assert_type(response, messages_pb2.SimpleResponse)
    return response


def make_stub() -> test_pb2_grpc.TestServiceStub:
    return test_pb2_grpc.TestServiceStub(grpc.insecure_channel("localhost:50051"))
PY
    check_consumer "$out" "$consumer_dir/grpc_proto_consumer.py"

    cat >"$consumer_dir/grpc_proto_negative.py" <<'PY'
from grpc.testing import messages_pb2
from grpc.testing import test_pb2_grpc


def use_stub(stub: test_pb2_grpc.TestServiceStub) -> None:
    stub.UnaryCall(messages_pb2.SimpleResponse())
PY
    check_negative_consumer "$out" "$consumer_dir/grpc_proto_negative.py" "$consumer_dir/grpc_proto_negative.log"
}

test_weaviate() {
    local dest="$THIRD_PARTY_DIR/weaviate"
    local out="$THIRD_PARTY_DIR/out/weaviate"
    local consumer_dir="$THIRD_PARTY_DIR/consumer"
    clone_weaviate "$dest" "$WEAVIATE_REF"
    mkdir -p "$out" "$consumer_dir"
    echo "[third_party] Generating Weaviate stubs"
    # message.proto is the cluster/raft RPC API (ClusterService). Its
    # generated modules land under api/ because cluster/proto is the
    # proto_path root Weaviate uses.
    "${protoc_cmd[@]}" \
        --proto_path="$dest/cluster/proto" \
        --mypy_out="$out" --mypy_grpc_out="$out" --python_out="$out" \
        "$dest/cluster/proto/api/message.proto"
    check_generated "$out"

    cat >"$consumer_dir/weaviate_consumer.py" <<'PY'
import typing

from api import message_pb2
from api import message_pb2_grpc


def use_stub(stub: message_pb2_grpc.ClusterServiceStub) -> message_pb2.JoinPeerResponse:
    response = stub.JoinPeer(message_pb2.JoinPeerRequest())
    typing.assert_type(response, message_pb2.JoinPeerResponse)
    return response
PY
    check_consumer "$out" "$consumer_dir/weaviate_consumer.py"

    cat >"$consumer_dir/weaviate_negative.py" <<'PY'
from api import message_pb2
from api import message_pb2_grpc


def use_stub(stub: message_pb2_grpc.ClusterServiceStub) -> None:
    stub.JoinPeer(message_pb2.ApplyRequest())
PY
    check_negative_consumer "$out" "$consumer_dir/weaviate_negative.py" "$consumer_dir/weaviate_negative.log"
}

test_opentelemetry_proto() {
    local dest="$THIRD_PARTY_DIR/opentelemetry-proto"
    local out="$THIRD_PARTY_DIR/out/opentelemetry-proto"
    local consumer_dir="$THIRD_PARTY_DIR/consumer"
    clone_pinned https://github.com/open-telemetry/opentelemetry-proto.git "$dest" "$OPENTELEMETRY_PROTO_REF"
    mkdir -p "$out" "$consumer_dir"
    echo "[third_party] Generating OpenTelemetry stubs"
    find "$dest/opentelemetry" -name "*.proto" -print0 | xargs -0 "${protoc_cmd[@]}" \
        --proto_path="$dest" \
        --mypy_out="$out" --mypy_grpc_out="$out" --python_out="$out"
    check_generated "$out"

    cat >"$consumer_dir/opentelemetry_consumer.py" <<'PY'
import typing

from opentelemetry.proto.collector.trace.v1 import trace_service_pb2
from opentelemetry.proto.collector.trace.v1 import trace_service_pb2_grpc


def use_stub(
    stub: trace_service_pb2_grpc.TraceServiceStub,
) -> trace_service_pb2.ExportTraceServiceResponse:
    response = stub.Export(trace_service_pb2.ExportTraceServiceRequest())
    typing.assert_type(response, trace_service_pb2.ExportTraceServiceResponse)
    return response
PY
    check_consumer "$out" "$consumer_dir/opentelemetry_consumer.py"

    cat >"$consumer_dir/opentelemetry_negative.py" <<'PY'
from opentelemetry.proto.collector.trace.v1 import trace_service_pb2_grpc
from opentelemetry.proto.logs.v1 import logs_pb2


def use_stub(stub: trace_service_pb2_grpc.TraceServiceStub) -> None:
    stub.Export(logs_pb2.LogRecord())
PY
    check_negative_consumer "$out" "$consumer_dir/opentelemetry_negative.py" "$consumer_dir/opentelemetry_negative.log"
}

projects="${THIRD_PARTY_PROJECTS:-grpc-proto weaviate opentelemetry-proto}"
read -ra project_list <<<"$projects"

for project in "${project_list[@]}"; do
    case "$project" in
        grpc-proto) test_grpc_proto ;;
        weaviate) test_weaviate ;;
        opentelemetry-proto) test_opentelemetry_proto ;;
        *)
            echo "[third_party] error: unknown project '$project'" >&2
            echo "[third_party] Known projects: grpc-proto weaviate opentelemetry-proto" >&2
            exit 2
            ;;
    esac
    echo "[third_party] $project passed"
done

echo "[third_party] All selected projects passed"
