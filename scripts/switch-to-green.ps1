Write-Host "Verifying Green deployment status..."
kubectl rollout status deployment/api-green --timeout=90s

Write-Host "Locking Blue DB (Read-Only)..."
python (Join-Path $PSScriptRoot "..\cutover_helper.py") --lock

Write-Host "Waiting 2s for Sync Worker to flush..."
Start-Sleep -Seconds 2

Write-Host "Routing traffic to GREEN..."
kubectl patch svc product-api-service -p '{\"spec\":{\"selector\":{\"track\":\"green\"}}}'

Write-Host "Done. Service status:"
kubectl get service product-api-service -o wide
kubectl get endpoints product-api-service
