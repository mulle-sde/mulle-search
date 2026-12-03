#! /usr/bin/env bash
#
# Shared helpers for mulle-search tests.
#

# shellcheck shell=bash

TEST_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"


fail()
{
   echo "FAIL: $*" >&2
   exit 1
}


expect_eq()
{
   local message="$1"
   local expected="$2"
   local actual="$3"

   if [ "${actual}" != "${expected}" ]
   then
      fail "${message}: expected '${expected}', got '${actual}'"
   fi
}


expect_contains()
{
   local message="$1"
   local needle="$2"
   local haystack="$3"

   case "${haystack}" in
      *"${needle}"*)
      ;;
      *)
         fail "${message}: '${needle}' not found in output:
${haystack}"
      ;;
   esac
}


expect_not_contains()
{
   local message="$1"
   local needle="$2"
   local haystack="$3"

   case "${haystack}" in
      *"${needle}"*)
         fail "${message}: '${needle}' unexpectedly found in output:
${haystack}"
      ;;
   esac
}


expect_file()
{
   local message="$1"
   local path="$2"

   [ -f "${path}" ] || fail "${message}: '${path}' is not a file"
}


expect_no_file()
{
   local message="$1"
   local path="$2"

   [ ! -e "${path}" ] || fail "${message}: '${path}' unexpectedly exists"
}


run_expect_fail()
{
   local message="$1"
   local needle="$2"
   shift 2

   if "$@" > "${TMP}/fail.out" 2>&1
   then
      fail "${message}: command unexpectedly succeeded"
   fi
   expect_contains "${message}" "${needle}" "`cat "${TMP}/fail.out"`"
}


#
# Start the deterministic fake Ollama endpoint.
#
#   start_fake_ollama <mode> <log> [<mapping>]
#
# mode: fixed | map | error
# Sets OLLAMA_PID and OLLAMA_URL.
#
start_fake_ollama()
{
   local mode="$1"
   local log="$2"
   local mapping="${3:-}"
   local portfile

   command -v python3 >/dev/null 2>&1 || fail "python3 is required for embed tests"

   portfile="${TMP}/ollama.port"
   rm -f "${portfile}"
   : > "${log}"

   python3 "${TEST_LIB_DIR}/fake-ollama.py" \
      --mode "${mode}" \
      --log "${log}" \
      --port-file "${portfile}" \
      ${mapping:+--map "${mapping}"} \
      > "${TMP}/ollama.out" 2> "${TMP}/ollama.err" &
   OLLAMA_PID=$!

   local i
   for i in `seq 1 200`
   do
      if [ -s "${portfile}" ]
      then
         break
      fi
      if ! kill -0 "${OLLAMA_PID}" 2>/dev/null
      then
         cat "${TMP}/ollama.err" >&2
         fail "fake ollama died while starting"
      fi
      sleep 0.05
   done

   [ -s "${portfile}" ] || fail "fake ollama did not report a port"
   OLLAMA_URL="http://127.0.0.1:`cat "${portfile}"`"
}


stop_fake_ollama()
{
   if [ -n "${OLLAMA_PID:-}" ]
   then
      kill "${OLLAMA_PID}" 2>/dev/null || true
      wait "${OLLAMA_PID}" 2>/dev/null || true
      OLLAMA_PID=
   fi
}


cleanup_test()
{
   stop_fake_ollama
   if [ -n "${TMP:-}" ]
   then
      rm -rf "${TMP}"
   fi
}
