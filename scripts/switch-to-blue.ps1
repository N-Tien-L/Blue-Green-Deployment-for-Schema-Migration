Write-Host "Verifying Blue deployment status..."
kubectl rollout status deployment/api-blue --timeout=90s

Write-Host "Routing traffic back to BLUE..."
kubectl patch svc product-api-service -p '{\"spec\":{\"selector\":{\"track\":\"blue\"}}}'

Write-Host "Unlocking Blue DB (Read/Write)..."
python (Join-Path $PSScriptRoot "..\cutover_helper.py") --unlock

Write-Host "Done. Service status:"
kubectl get service product-api-service -o wide
kubectl get endpoints product-api-service
