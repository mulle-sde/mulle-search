#!/bin/sh

set -eu

model="${OLLAMA_EMBED_MODEL:-nomic-embed-text}"
pull="${OLLAMA_EMBED_PULL:-1}"
host="${OLLAMA_HOST:-0.0.0.0:11434}"

server_pid=""

cleanup()
{
   trap - INT TERM
   if [ -n "${server_pid}" ]
   then
      kill "${server_pid}" 2>/dev/null || true
      wait "${server_pid}" 2>/dev/null || true
   fi
}

trap cleanup INT TERM

echo "Starting Ollama on ${host}" >&2
ollama serve &
server_pid=$!

attempt=0
while ! ollama list >/dev/null 2>&1
do
   if ! kill -0 "${server_pid}" 2>/dev/null
   then
      wait "${server_pid}" || true
      echo "Ollama server exited before becoming ready" >&2
      exit 1
   fi

   attempt=$(( attempt + 1 ))
   if [ "${attempt}" -ge 120 ]
   then
      echo "Ollama did not become ready within 120 seconds" >&2
      cleanup
      exit 1
   fi
   sleep 1
done
echo "Ollama is ready" >&2

if [ "${pull}" != "0" ]
then
   if ollama show "${model}" >/dev/null 2>&1
   then
      echo "Embedding model ${model} is already available" >&2
   else
      echo "Pulling embedding model ${model}" >&2
      if ollama pull "${model}"
      then
         echo "Embedding model ${model} is ready" >&2
      else
         echo "WARNING: could not pull ${model}; run \"ollama pull ${model}\" in the container" >&2
      fi
   fi
fi

wait "${server_pid}"
