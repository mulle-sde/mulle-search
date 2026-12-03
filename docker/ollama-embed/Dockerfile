ARG OLLAMA_IMAGE=ollama/ollama:latest
FROM ${OLLAMA_IMAGE}

ENV OLLAMA_HOST=0.0.0.0:11434 \
    OLLAMA_KEEP_ALIVE=30m \
    OLLAMA_EMBED_MODEL=nomic-embed-text \
    OLLAMA_EMBED_PULL=1

COPY entrypoint.sh /usr/local/bin/ollama-embed-entrypoint
RUN chmod +x /usr/local/bin/ollama-embed-entrypoint

EXPOSE 11434

HEALTHCHECK --interval=10s --timeout=5s --start-period=30s --retries=12 \
   CMD ollama list >/dev/null 2>&1 || exit 1

ENTRYPOINT ["/usr/local/bin/ollama-embed-entrypoint"]
