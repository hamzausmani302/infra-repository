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


## avg latency of each service
0.001 * sum by (destination_app, response_code) (
  rate(istio_request_duration_milliseconds_sum{destination_app!='unknown'}[5m])
)
/ on (destination_app, response_code)
sum by (destination_app, response_code) (
  rate(istio_request_duration_milliseconds_count{destination_app!='unknown'}[5m])
)   

## P10 , P90 and P50 latencies
histogram_quantile(
  0.5,
  sum by (le, destination_app) (
    rate(istio_request_duration_milliseconds_bucket[5m])
  )
)


# HTTP Request
## breakdown of status codes for services
sum by (response_code, destination_app) (
  istio_requests_total{destination_app != "unknown"}
)
/
scalar(sum(istio_requests_total{destination_app != 'unknown'}))

## 2xx requests
sum by (response_code, destination_app) (
    istio_requests_total{destination_app != "unknown", response_code=~"2\\d\\d"}
)
/
scalar(sum(istio_requests_total{destination_app != 'unknown'}))

## Internal Server Error requests
sum by (response_code, destination_app) (
    istio_requests_total{destination_app != "unknown", response_code=~"5\\d\\d"}
)
/
scalar(sum(istio_requests_total{destination_app != 'unknown'}))
## Unauthoized requests percentage
sum by (response_code, destination_app) (
    istio_requests_total{destination_app != "unknown", response_code=~"401|403"}
)
/
scalar(sum(istio_requests_total{destination_app != 'unknown'}))

## Other errors percentage
sum by (response_code, destination_app) (
    istio_requests_total{destination_app != "unknown"}
)
/
scalar(sum(istio_requests_total{destination_app != 'unknown'}))

