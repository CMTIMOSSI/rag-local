$fecha = Get-Date -Format "yyyy-MM-dd_HHmm"
New-Item -ItemType Directory -Force -Path backups | Out-Null
docker exec pgvector pg_dump -U postgres -d postgres -F c -f /tmp/rag_backup.dump
docker cp pgvector:/tmp/rag_backup.dump "backups/rag_$fecha.dump"
Write-Host "Backup creado: backups/rag_$fecha.dump"