# Metrics being used

## Getting CPU request precentage
(sum by (pod, namespace) (rate(container_cpu_usage_seconds_total{namespace=~'default|monitoring'}[5m])) / on(pod, namespace) sum by (pod, resource, namespace) (kube_pod_container_resource_requests{namespace=~'default|monitoring', resource='cpu'})) * 100

## Getting Mem request percentage
(container_memory_working_set_bytes{namespace=~'default|monitoring'}  / on(pod, namespace) kube_pod_container_resource_requests{namespace=~'default|monitoring', resource='memory'}) * 100

## number of pod running / pending / error
 sum by (phase) (
 kube_pod_status_phase{namespace=~'default|monitoring', phase !='Unknown'} 
)

## number of running pods 
count (
 kube_pod_status_ready{namespace=~'default|monitoring', condition='true'} 
)

## number of namespaces
count(kube_namespace_created)