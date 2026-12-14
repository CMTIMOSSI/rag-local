# RAG local: asistente de consulta sobre documentos privados

Asistente que responde preguntas sobre una carpeta de PDFs usando solo su contenido, cita las fuentes (archivo, página y link) y corre **100% local**: los documentos no salen de la máquina.

Construido como proyecto de aprendizaje de punta a punta: ingesta, búsqueda vectorial, guardrails, operación y evaluación.

## Problema

Los equipos tienen conocimiento repartido en documentos (manuales, normativas, procedimientos) que nadie lee completos. Las herramientas de chat en la nube no siempre son una opción cuando los documentos son confidenciales.

Objetivo: responder preguntas con fuente verificable, decir "no está" cuando la respuesta no está, y no mandar datos a terceros.

## Arquitectura

```
Google Drive (PDFs)
   │  ingesta incremental (solo archivos nuevos o modificados)
   ▼
n8n ── chunking (800 / 100 overlap) ── embeddings (Ollama, nomic-embed-text, 768d)
   │
   ▼
Postgres + pgvector (índice HNSW, distancia coseno)
   ▲
   │  consulta
Chat (Basic Auth) → clasificador de tema → búsqueda top 8 → filtro (umbral + largo mínimo)
                  → ¿hay contexto? → LLM (qwen2.5:3b, temperatura 0) → atribución de fuentes
```

Componentes: **n8n** (orquestación), **Ollama** (embeddings y LLM locales), **Postgres + pgvector** (vectores), **Docker Compose** (despliegue).

## Decisiones de diseño

| Decisión | Por qué |
|---|---|
| Todo local (Ollama) | Privacidad: los documentos y las preguntas no salen de la máquina. Costo: menor calidad que un modelo grande en la nube. |
| pgvector en lugar de un vector store en memoria | Persistencia, SQL para inspeccionar y depurar, backup estándar (`pg_dump`). |
| Ingesta incremental con tabla de control | Reprocesar todo en cada corrida no escala. Se detectan cambios por `modifiedTime`, se borran los fragmentos viejos del archivo y se reinsertan. |
| Clasificador de tema antes de buscar | Rechaza preguntas fuera de dominio sin gastar búsqueda ni generación. |
| Filtro por distancia y largo mínimo | Descarta fragmentos lejanos y encabezados de página que agregan ruido. |
| Si no queda contexto, no se llama al LLM | Evita que el modelo responda con conocimiento propio (caso detectado en las evals). |
| Atribución en una segunda llamada | Pedir respuesta + fuentes en JSON degradaba la respuesta en un modelo de 3B. Separarlo mejoró ambas. |
| Reintentos solo en nodos idempotentes | Reintentar un insert puede duplicar datos; reintentar una lectura no. |
| Workflow de errores con alerta a Telegram | Las fallas en producción se enteran solas, no cuando alguien se queja. |

## Evaluación

Análisis de errores sobre 20 preguntas: 12 con respuesta en los documentos, 4 sin respuesta y 4 fuera de tema. Cada falla se clasificó en la **primera etapa del pipeline donde falla** (clasificador, recuperación, filtro, chunking, generación, alucinación, rechazo indebido, atribución).

**Iteración 1 (umbral de distancia 0.30)**
- Con respuesta: 7 de 12 correctas.
- Sin respuesta: 4 de 4 respondieron "No está en los documentos".
- Fuera de tema: 3 de 4 rechazadas.

**Hallazgos**
1. **El umbral descartaba respuestas buenas.** En dos preguntas el fragmento correcto se recuperó (distancias 0.315 y 0.343) y el filtro lo descartó. Las preguntas sin respuesta tenían fragmentos a 0.26–0.37: **las distancias se superponen y ningún umbral separa los dos grupos**. El guardrail que realmente funcionaba era la instrucción del prompt.
2. **Agujero en el guardrail.** Una pregunta fuera de tema pasó el clasificador y el LLM respondió con conocimiento propio porque no había contexto.
3. **Clasificador inestable.** La misma pregunta fue aceptada en una corrida y rechazada en otra.
4. **Calidad del modelo de 3B.** Respuestas con mezcla de idioma o con errores puntuales.

**Cambios y resultado (iteración 2)**
- Umbral a 0.35 y corte sin LLM cuando no queda contexto: se recuperaron las 2 respuestas y el caso fuera de tema quedó frenado por la nueva capa.
- **Costo:** apareció 1 alucinación en una pregunta sin respuesta, por usar un umbral más permisivo.
- Se probó temperatura 0 en el clasificador y un prompt más estricto ("si el contexto solo habla de temas relacionados, respondé que no está"). **La alucinación persistió**: el modelo de 3B no sigue esa instrucción cuando el contexto es parecido. El arreglo requiere otra capa (un LLM que verifique si la respuesta está respaldada por el contexto) o un modelo más grande.

**Límite de esta evaluación:** 20 preguntas sirven para encontrar patrones de falla, no para afirmar un porcentaje de precisión. El umbral se ajustó con las mismas preguntas, así que la iteración 2 está sesgada a favor; validarlo requiere preguntas nuevas.

## Limitaciones conocidas

- El modelo de 3B alucina con contexto parecido pero no pertinente.
- Si un archivo se borra de Drive, sus fragmentos no se borran de la base.
- Evals manuales: no se re-ejecutan automáticamente ante cada cambio.
- Depende de n8n para ejecutarse; su licencia no permite revenderlo como servicio a terceros.

## Cómo levantarlo

Requisitos: Docker Desktop, Ollama, una cuenta de Google con la carpeta de PDFs.

1. Modelos:
   ```
   ollama pull nomic-embed-text
   ollama pull qwen2.5:3b
   ```
2. Crear `.env` con `POSTGRES_PASSWORD=...`, crear los volúmenes y levantar:
   ```
   docker volume create pgdata
   docker volume create n8n_data
   docker compose up -d
   ```
3. En n8n (`http://localhost:5678`), importar los workflows de `workflows/`, crear las credenciales (Google Drive OAuth2, Postgres, Ollama, Telegram) y reemplazar `TU_CARPETA_DRIVE` y `TU_CHAT_ID`.
4. Correr **RAG - Ingesta** y publicar **RAG - Chat**.

Backup: `.\backup.ps1` genera un `pg_dump` en `backups/` (restauración probada).

## Próximos pasos

- Evals automáticas (Hit@k, MRR) que se corran ante cada cambio.
- Verificación de fidelidad: un segundo paso que compruebe que la respuesta está respaldada por el contexto antes de mostrarla.
- Reranking de los fragmentos recuperados.
- Modelo de embeddings multilingüe (`bge-m3`) y búsqueda híbrida (vectorial + palabras clave).
- Memoria de conversación.
- Borrado de fragmentos de archivos eliminados en Drive.
- Ingesta desde carpeta local, para entornos sin acceso a la nube.
- Reescritura en Python (LangChain / LangGraph) para no depender de n8n.
