#!/bin/sh
set +x
set -eu

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

k() {
    kubectl --context "$DELIVERY_SANDBOX_CONTEXT" --request-timeout=10s "$@"
}

snapshot() {
    app=$(k -n "$DELIVERY_ARGOCD_NAMESPACE" get application "$DELIVERY_SANDBOX_APPLICATION" -o json) || exit 1
    printf '%s\n' "$app" | jq -e \
        --arg revision "$DELIVERY_SANDBOX_REVISION" \
        --arg path "$DELIVERY_SANDBOX_PATH" \
        --arg namespace "$DELIVERY_SANDBOX_NAMESPACE" '
        .spec.source.path == $path and
        .spec.destination.server == "https://kubernetes.default.svc" and
        .spec.destination.namespace == $namespace and
        .status.sync.revision == $revision and
        .status.sync.status == "Synced" and .status.health.status == "Healthy"
    ' >/dev/null || fail 'Sandbox Argo CD Application is not healthy at the expected revision and destination'

    deployment=$(k -n "$DELIVERY_SANDBOX_NAMESPACE" get deployment "$DELIVERY_SERVICE" -o json) || exit 1
    expected_replicas=$(printf '%s\n' "$deployment" | jq -er \
        --arg image "$DELIVERY_IMAGE" --arg service "$DELIVERY_SERVICE" '
        .spec.replicas as $replicas |
        select($replicas > 0 and .status.observedGeneration == .metadata.generation and
            .status.updatedReplicas == $replicas and .status.availableReplicas == $replicas and
            .status.replicas == $replicas and
            any(.spec.template.spec.containers[]; .name == $service and .image == $image)) |
        $replicas
    ') || fail 'Sandbox Deployment has not finished rolling out the expected image'
    deployment_id=$(printf '%s\n' "$deployment" | jq -er '.metadata.uid')
    generation=$(printf '%s\n' "$deployment" | jq -er '.metadata.generation')

    endpoints=$(k -n "$DELIVERY_SANDBOX_NAMESPACE" get endpointslices \
        -l "kubernetes.io/service-name=$DELIVERY_SERVICE" -o json) || exit 1
    ready_pods=$(printf '%s\n' "$endpoints" | jq -er --arg namespace "$DELIVERY_SANDBOX_NAMESPACE" '
        [.items[].endpoints[] | select(.conditions.ready == true) |
            if .conditions.terminating == true or .targetRef.kind != "Pod" or
                .targetRef.namespace != $namespace or (.targetRef.uid // "") == ""
            then error("Expected a ready sandbox Pod endpoint")
            else [.targetRef.name, .targetRef.uid] | @tsv end] | unique | .[]
    ') || fail 'Sandbox Service has no ready Pod endpoints'
    [ "$(printf '%s\n' "$ready_pods" | wc -l | tr -d ' ')" = "$expected_replicas" ] ||
        fail 'Sandbox Service endpoints do not match the Deployment replica count'

    printf '%s\n' "$ready_pods" | while IFS="$(printf '\t')" read -r name uid; do
        pod=$(k -n "$DELIVERY_SANDBOX_NAMESPACE" get pod "$name" -o json) || exit 1
        replica_set=$(printf '%s\n' "$pod" | jq -er --arg uid "$uid" \
            --arg image "$DELIVERY_IMAGE" --arg service "$DELIVERY_SERVICE" '
            select(.metadata.uid == $uid and .metadata.deletionTimestamp == null and
                any(.status.conditions[]; .type == "Ready" and .status == "True") and
                any(.spec.containers[]; .name == $service and .image == $image) and
                any(.status.containerStatuses[]; .name == $service and .ready and
                    (.imageID // "") != "")) |
            .metadata.ownerReferences[] | select(.controller and .kind == "ReplicaSet") |
            [.name, .uid] | @tsv
        ') || fail 'Sandbox Service routes to a Pod outside the expected release'
        rs_name=${replica_set%%"$(printf '\t')"*}
        rs_uid=${replica_set#*"$(printf '\t')"}
        rs=$(k -n "$DELIVERY_SANDBOX_NAMESPACE" get replicaset "$rs_name" -o json) || exit 1
        printf '%s\n' "$rs" | jq -e --arg uid "$rs_uid" --arg owner "$deployment_id" '
            .metadata.uid == $uid and
            any(.metadata.ownerReferences[]; .controller and .kind == "Deployment" and .uid == $owner)
        ' >/dev/null || fail 'Sandbox Service routes to a Pod owned by another Deployment'
    done || exit 1
    printf '%s\n' "$deployment_id" "$generation" "$ready_pods"
}

before=$(snapshot) || exit 1
# Service의 Ready 엔드포인트에서 고른 Pod에 직접 연결해 검사 대상을 고정한다.
target_pod=$(printf '%s\n' "$before" | sed -n '3p' | cut -f 1)
forward_log=$(mktemp)
forward_pid=''
cleanup() {
    if [ -n "$forward_pid" ]; then
        kill "$forward_pid" 2>/dev/null || :
        wait "$forward_pid" 2>/dev/null || :
    fi
    rm -f "$forward_log"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

kubectl --context "$DELIVERY_SANDBOX_CONTEXT" -n "$DELIVERY_SANDBOX_NAMESPACE" \
    port-forward --address 127.0.0.1 "pod/$target_pod" ":$DELIVERY_POD_PORT" \
    >"$forward_log" 2>&1 &
forward_pid=$!
attempt=0
while [ "$attempt" -lt 10 ]; do
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9][0-9]*\) -> .*/\1/p' "$forward_log")
    [ -z "$port" ] || break
    kill -0 "$forward_pid" 2>/dev/null || break
    attempt=$((attempt + 1))
    sleep 1
done
if [ -z "$port" ]; then
    cat "$forward_log" >&2
    fail 'Could not forward the verified sandbox Pod port'
fi

export DELIVERY_SANDBOX_URL="http://127.0.0.1:$port"
sh -e ./smoke-test.sh
after=$(snapshot) || exit 1
[ "$before" = "$after" ] || fail 'Sandbox rollout changed during smoke verification'
