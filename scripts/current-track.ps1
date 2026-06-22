$track = kubectl get service product-api-service -o jsonpath='{.spec.selector.track}'
Write-Host "=========================================="
Write-Host "Current service selector track: $track"
Write-Host "=========================================="
kubectl get pods -l app=product-api --show-labels
