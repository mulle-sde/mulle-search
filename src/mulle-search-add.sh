# shellcheck shell=bash


MULLE__SEARCH_ADD_SH="included"


if [ -z "${MULLE__SEARCH_COMMON_SH}" ]
then
   . "${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-common.sh"
fi


#
# The database lives in a single SQLite file, shared by every project on
# this machine. It is a cache, not a source of truth: it can be deleted and
# rebuilt at any time.
#
search::add::usage()
{
   [ "$#" -ne 0 ] && log_error "$*"

   include "usage"

   cat <<EOF >&2
Usage:
   ${MULLE_USAGE_NAME} add [options] [<dir>|<file> ...]

   Add markdown documents to the shared search database. Without
   arguments the current directory is added. Directory input defaults to
   README.md and dox/**/*.md; use --docs-dir to select other subdirectories.
   With --kind api, add one API file or a directory of API markdown files.
   With --kind howto, add a howto corpus directory or one howto markdown file.

   The database is incremental: unchanged files are skipped without writing,
   and a file older than its stored location mtime is not ingested.

Options:
   --all              : add every *.md below directory input
   --brain <name>     : add one howto brain from the brain store
   --brains           : add all howto brains (TOC rows)
   --brains-dir <dir> : brain store root (default: ~/.mulle/etc/howto/brains)
   --db <path>        : database path (default: ~/.mulle/var/docsearch/index.db)
   --docs-dir <dir>   : add *.md below this project-relative directory
                        (repeatable; overrides README.md/dox selection)
   --dry-run          : show what would be added, do not write
   --global           : tag the added source as globally visible
   --kind <kind>      : document kind for files (docs, api, or howto;
                        default: docs)
   --rebuild          : delete and rebuild the database from scratch
   --ref <ref>        : location ref override for file input
   --repo <name>      : tag the added source with this project/dependency
   --title <title>    : title override for API file input

Without --repo or --global, a source is global for backwards compatibility.
With --repo, a source is visible only to queries that pass that repo.
EOF
   exit 1
}


#
# Return "sha|mtime" for the location (source_id, ref), if it exists.
#
search::add::location_state()
{
   log_entry "search::add::location_state" "$@"

   local dbpath="$1"
   local source_id="$2"
   local ref="$3"

   local esc_ref

   esc_ref="`printf "%s" "${ref}" | sed "s/'/''/g"`"

   sqlite3 -separator '|' "${dbpath}" "SELECT d.sha, l.mtime_ns
      FROM locations l
      JOIN docs d ON d.id = l.doc_id
      WHERE l.source_id = ${source_id}
        AND l.relpath = '${esc_ref}'
      LIMIT 1;"
}


#
# A file older than the already stored location must not overwrite it. This
# is the cheap check before hashing.
#
search::add::location_is_newer()
{
   log_entry "search::add::location_is_newer" "$@"

   local dbpath="$1"
   local source_id="$2"
   local ref="$3"
   local mtime_ns="$4"

   local state
   local existing_mtime

   state="`search::add::location_state "${dbpath}" "${source_id}" "${ref}"`"
   [ -z "${state}" ] && return 1

   existing_mtime="${state#*|}"
   case "${existing_mtime}" in
      ''|*[!0-9]*)
         return 1
      ;;
   esac

   [ "${existing_mtime}" -gt "${mtime_ns:-0}" ]
}


#
# Emit the SQL that records a document, its chunks and its location.
#
# The body is never stored: the text (a file or a synthesized howto text) is
# split into chunks and only chunk text is kept. A location with the same sha
# is left completely alone; a location newer than the incoming file wins.
#
search::add::emit_document()
{
   log_entry "search::add::emit_document" "$@"

   local dbpath="$1"
   local source_id="$2"
   local kind="$3"
   local ref="$4"
   local origin="$5"
   local sha="$6"
   local title="$7"
   local textfile="$8"
   local mtime_ns="$9"
   local size="${10}"
   local chunk_title="${11}"

   local esc_title
   local esc_chunk_title
   local esc_ref
   local esc_origin

   if [ -z "${chunk_title}" ]
   then
      chunk_title="${title}"
   fi

   esc_title="`printf "%s" "${title}" | sed "s/'/''/g"`"
   esc_chunk_title="`printf "%s" "${chunk_title}" | sed "s/'/''/g"`"
   esc_ref="`printf "%s" "${ref}" | sed "s/'/''/g"`"
   esc_origin="`printf "%s" "${origin}" | sed "s/'/''/g"`"

   local state
   local existing_sha
   local existing_mtime

   state="`search::add::location_state "${dbpath}" "${source_id}" "${ref}"`"
   if [ -n "${state}" ]
   then
      existing_sha="${state%%|*}"
      existing_mtime="${state#*|}"

      #
      # Unchanged content: do not touch docs, chunks, vectors or locations.
      #
      if [ "${existing_sha}" = "${sha}" ]
      then
         return 0
      fi

      #
      # The database already has a newer copy at this location.
      #
      case "${existing_mtime}" in
         ''|*[!0-9]*)
         ;;
         *)
            if [ "${existing_mtime}" -gt "${mtime_ns:-0}" ]
            then
               return 0
            fi
         ;;
      esac
   fi

   #
   # Content-addressed: a sha already seen (this run or a previous one) is
   # not re-inserted or re-chunked. The chunk title carries title + keywords
   # for lexical and embedding weight.
   #
   if [ -z "${MULLE__SEARCH_SEEN_SHAS[$sha]:-}" ]
   then
      cat <<EOF
INSERT INTO docs (sha, title, kind, updated_at)
   VALUES ('${sha}', '${esc_title}', '${kind}', datetime('now'))
   ON CONFLICT(sha) DO NOTHING;
EOF
      search::add::emit_chunks "${textfile}" "${sha}" "${esc_chunk_title}"
      MULLE__SEARCH_SEEN_SHAS[$sha]="1"
   fi

   cat <<EOF
DELETE FROM locations
   WHERE source_id = ${source_id} AND relpath = '${esc_ref}';
INSERT INTO locations (doc_id, source_id, origin, ref, relpath, mtime_ns, size)
   SELECT id, ${source_id}, '${esc_origin}', '${esc_ref}', '${esc_ref}', ${mtime_ns}, ${size}
     FROM docs WHERE sha = '${sha}'
   ON CONFLICT(doc_id, source_id, relpath) DO UPDATE SET
      mtime_ns = ${mtime_ns}, size = ${size};
EOF
}


#
# File document wrapper: hash the file, title from basename, text is the file.
#
search::add::emit_doc_sql()
{
   log_entry "search::add::emit_doc_sql" "$@"

   local dbpath="$1"
   local source_id="$2"
   local kind="$3"
   local relpath="$4"
   local abspath="$5"
   local mtime_ns="$6"
   local size="$7"

   local sha

   if search::add::location_is_newer "${dbpath}" "${source_id}" "${relpath}" "${mtime_ns}"
   then
      return 0
   fi

   sha="`sha256sum "${abspath}" | cut -d' ' -f1`"
   if [ -z "${sha}" ]
   then
      log_warning "Could not hash \"${abspath}\", skipping"
      return 0
   fi

   r_basename "${abspath}"
   local title="${RVAL}"

   search::add::emit_document "${dbpath}" "${source_id}" "${kind}" \
      "${relpath}" "${abspath}" "${sha}" "${title}" "${abspath}" \
      "${mtime_ns}" "${size}"
}


#
# Split a text file into chunks (awk) and emit one INSERT each. Chunk text is
# transported as hex to avoid SQL quoting of newlines and quotes.
#
search::add::emit_chunks()
{
   log_entry "search::add::emit_chunks" "$@"

   local textfile="$1"
   local sha="$2"
   local esc_chunk_title="$3"

   local chunker="${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-chunk.awk"

   if [ ! -f "${chunker}" ]
   then
      fail "Missing chunker \"${chunker}\""
   fi

   local ordinal
   local chunk
   local hex

   ordinal=0
   while IFS= read -r -d $'\036' chunk || [ -n "${chunk}" ]
   do
      hex="`printf '%s' "${chunk}" | od -An -v -tx1 | tr -d ' \n'`"
      [ -z "${hex}" ] && continue

      printf "INSERT OR IGNORE INTO chunks (doc_id, ordinal, title, text)\n   SELECT id, %d, '%s', CAST(X'%s' AS TEXT) FROM docs WHERE sha = '%s';\n" \
         "${ordinal}" "${esc_chunk_title}" "${hex}" "${sha}"
      ordinal=$(( ordinal + 1 ))
   done < <(awk -v min="${MULLE__SEARCH_CHUNK_MIN}" \
                -v max="${MULLE__SEARCH_CHUNK_MAX}" \
                -v ovl="${MULLE__SEARCH_CHUNK_OVERLAP}" \
                -f "${chunker}" "${textfile}")
}


#
# Read the frontmatter fields of a howto stub that the indexer needs:
# brain_id, keywords, brain_url, brain_allow_local, topic, member.
#
search::add::howto_fields()
{
   log_entry "search::add::howto_fields" "$@"

   awk '
      NR == 1 && /^---[[:space:]]*$/ { fm = 1; next }
      fm && /^---[[:space:]]*$/ { exit }
      fm {
         if (match($0, /^[A-Za-z_]+:/))
         {
            k = substr($0, 1, RLENGTH - 1);
            v = substr($0, RLENGTH + 1);
            sub(/^[[:space:]]+/, "", v);
            sub(/[[:space:]]+$/, "", v);
            val[k] = v;
         }
      }
      END {
         #
         # \037 (unit separator), not tab: bash `read` collapses empty
         # fields when IFS holds whitespace, which would shift every field
         # after a missing keyword line.
         #
         printf "%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n",
            val["brain_id"], val["keywords"], val["summary"],
            val["brain_url"], val["brain_allow_local"],
            val["brain_allow_http"], val["topic"], val["member"];
      }' "$1"
}


#
# Write a markdown file to stdout with leading YAML frontmatter and leading
# HTML metadata comments removed. The comments are metadata for the brain/API
# tooling, not document body text.
#
search::add::strip_frontmatter()
{
   log_entry "search::add::strip_frontmatter" "$@"

   awk '
      NR == 1 && $0 == "---" { fm = 1; next }
      fm { if ($0 == "---") { fm = 0 }; next }
      !body {
         if ($0 ~ /^[[:space:]]*$/)
            next;
         if ($0 ~ /^[[:space:]]*<!--/)
         {
            if ($0 !~ /-->/)
               comment = 1;
            next;
         }
         body = 1;
      }
      comment {
         if ($0 ~ /-->/)
            comment = 0;
         next;
      }
      { print }' "$1"
}


#
# First markdown heading of a file, used as a title fallback.
#
search::add::first_heading()
{
   log_entry "search::add::first_heading" "$@"

   awk '
      /^#[[:space:]]+/ {
         sub(/^#[[:space:]]+/, "");
         sub(/[[:space:]]+$/, "");
         print;
         exit
      }' "$1"
}


#
# Register a source with its visibility. Existing sources are updated, so a
# re-indexing can add or change the repo tag without touching documents.
#
search::add::source_id()
{
   log_entry "search::add::source_id" "$@"

   local dbpath="$1"
   local kind="$2"
   local name="$3"
   local root="$4"
   local repo="$5"
   local visibility="$6"

   local esc_name
   local esc_root
   local esc_repo
   local esc_visibility

   esc_name="`printf "%s" "${name}" | sed "s/'/''/g"`"
   esc_root="`printf "%s" "${root}" | sed "s/'/''/g"`"
   esc_repo="`printf "%s" "${repo}" | sed "s/'/''/g"`"
   esc_visibility="`printf "%s" "${visibility}" | sed "s/'/''/g"`"

   sqlite3 "${dbpath}" "INSERT INTO sources (kind, name, root, repo, visibility, updated_at) VALUES ('${kind}', '${esc_name}', '${esc_root}', '${esc_repo}', '${esc_visibility}', datetime('now')) ON CONFLICT(kind, root) DO UPDATE SET name = excluded.name, repo = excluded.repo, visibility = excluded.visibility, updated_at = datetime('now') WHERE name != excluded.name OR repo IS NOT excluded.repo OR visibility IS NOT excluded.visibility; SELECT id FROM sources WHERE kind = '${kind}' AND root = '${esc_root}';"
}


#
# Extract the standard API keyword comment from an api/toc/index.md file.
#
search::add::api_keywords()
{
   log_entry "search::add::api_keywords" "$@"

   local file="$1"

   [ -f "${file}" ] || return 0

   awk '
      /<!--/ {
         line = $0;
         sub(/^.*<!--[[:space:]]*/, "", line);
         if (tolower(line) ~ /^keywords:/)
         {
            sub(/^[Kk]eywords:[[:space:]]*/, "", line);
            sub(/[[:space:]]*-->.*$/, "", line);
            print line;
            exit;
         }
      }' "${file}"
}


#
# Index one API markdown file. mulle-sde chooses the file and repo; this is
# deliberately not a dependency scanner.
#
search::add::index_api_file()
{
   log_entry "search::add::index_api_file" "$@"

   local dbpath="$1"
   local delfile="$2"
   local source_id="$3"
   local repo="$4"
   local file="$5"
   local ref_override="$6"
   local title_override="$7"
   local ref_default="$8"

   local title
   local keywords
   local ref
   local chunk_title
   local sha
   local mtime_ns
   local size
   local bodyfile
   local esc_ref

   if [ -n "${title_override}" ]
   then
      title="${title_override}"
   else
      title="`search::add::first_heading "${file}"`"
   fi
   if [ -z "${title}" ]
   then
      if [ -n "${repo}" ]
      then
         title="${repo} API"
      else
         r_basename "${file}"
         title="${RVAL}"
      fi
   fi

   keywords="`search::add::api_keywords "${file}"`"

   if [ -n "${ref_override}" ]
   then
      ref="${ref_override}"
   elif [ -n "${ref_default}" ]
   then
      ref="${ref_default}"
   elif [ -n "${repo}" ]
   then
      ref="${repo}"
   else
      r_basename "${file}"
      ref="${RVAL}"
   fi

   chunk_title="${title}"
   if [ -n "${keywords}" ]
   then
      chunk_title="${chunk_title} ${keywords}"
   fi

   mtime_ns="`stat -c %Y "${file}" 2>/dev/null || stat -f %m "${file}" 2>/dev/null`"
   size="`stat -c %s "${file}" 2>/dev/null || stat -f %z "${file}" 2>/dev/null`"

   esc_ref="`printf "%s" "${ref}" | sed "s/'/''/g"`"
   printf "INSERT INTO _seen (source_id, relpath) VALUES (%s, '%s');\n" "${source_id}" "${esc_ref}" >> "${delfile}"

   if search::add::location_is_newer "${dbpath}" "${source_id}" "${ref}" "${mtime_ns:-0}"
   then
      return 0
   fi

   #
   # Include title and keywords in the hash: the same API body may be
   # presented under different dependency names. Index the body without its
   # leading metadata comment, but keep the comment's keywords in the title.
   #
   r_make_tmp
   bodyfile="${RVAL}"
   search::add::strip_frontmatter "${file}" > "${bodyfile}"

   sha="`{ printf '%s\n' "${title}"; printf '%s\n' "${keywords}"; cat "${bodyfile}"; } | sha256sum | cut -d' ' -f1`"
   if [ -z "${sha}" ]
   then
      rm -f "${bodyfile}"
      log_warning "Could not hash \"${file}\", skipping"
      return 0
   fi

   search::add::emit_document "${dbpath}" "${source_id}" "api" \
      "${ref}" "${file}" "${sha}" "${title}" "${bodyfile}" \
      "${mtime_ns:-0}" "${size:-0}" "${chunk_title}"

   rm -f "${bodyfile}"
}


#
# Read a frontmatter value from a brain manifest.
#
search::add::howto_manifest_value()
{
   log_entry "search::add::howto_manifest_value" "$@"

   local file="$1"
   local key="$2"

   [ -f "${file}" ] || return 0

   awk -v key="${key}" '
      NR == 1 && /^---[[:space:]]*$/ { fm = 1; next }
      fm && /^---[[:space:]]*$/ { exit }
      fm && index($0, key ":") == 1 {
         v = substr($0, length(key) + 2);
         sub(/^[[:space:]]+/, "", v);
         sub(/[[:space:]]+$/, "", v);
         gsub(/^"|"$/, "", v);
         print v;
         exit;
      }' "${file}"
}


#
# Read the frontmatter fields of a standalone howto document.
#
search::add::howto_doc_fields()
{
   log_entry "search::add::howto_doc_fields" "$@"

   awk '
      NR == 1 && /^---[[:space:]]*$/ { fm = 1; next }
      fm && /^---[[:space:]]*$/ { exit }
      fm {
         if (match($0, /^[A-Za-z_]+:/))
         {
            k = substr($0, 1, RLENGTH - 1);
            v = substr($0, RLENGTH + 1);
            sub(/^[[:space:]]+/, "", v);
            sub(/[[:space:]]+$/, "", v);
            gsub(/^"|"$/, "", v);
            val[k] = v;
         }
      }
      END {
         printf "%s\037%s\037%s\037%s\037%s\037%s\n",
            val["title"], val["role"], val["topic"],
            val["member"], val["keywords"], val["summary"];
      }' "$1"
}


#
# Index one standalone howto markdown file as kind "howto". Unlike brain
# stubs, these files carry their own body. BRAIN.md supplies an optional
# brain prefix for the selector.
#
search::add::index_howto_file()
{
   log_entry "search::add::index_howto_file" "$@"

   local dbpath="$1"
   local delfile="$2"
   local source_id="$3"
   local root="$4"
   local brain="$5"
   local file="$6"

   local fields
   local title
   local role
   local topic
   local member
   local keywords
   local summary
   local ref
   local relpath
   local esc_ref
   local chunk_title
   local sha
   local mtime_ns
   local size
   local bodyfile

   fields="`search::add::howto_doc_fields "${file}"`"
   IFS=$'\037' read -r title role topic member keywords summary <<< "${fields}"

   if [ -n "${role}" ] && [ -n "${topic}" ]
   then
      ref="${role}/${topic}"
      if [ -n "${member}" ] && [ "${member}" != "index" ]
      then
         ref="${ref}/${member}"
      fi
   else
      r_relative_path_between "${file}" "${root}"
      relpath="${RVAL}"
      case "${relpath}" in
         */index.md)
            ref="${relpath%/index.md}"
         ;;

         *.md)
            ref="${relpath%.md}"
         ;;

         *)
            ref="${relpath}"
         ;;
      esac
   fi

   if [ -n "${brain}" ]
   then
      ref="${brain}/${ref}"
   fi

   if [ -z "${title}" ]
   then
      title="`search::add::first_heading "${file}"`"
   fi
   [ -n "${title}" ] || title="${ref}"
   [ -n "${ref}" ] || return 0

   chunk_title="${title}"
   [ -n "${keywords}" ] && chunk_title="${chunk_title} ${keywords}"

   mtime_ns="`stat -c %Y "${file}" 2>/dev/null || stat -f %m "${file}" 2>/dev/null`"
   size="`stat -c %s "${file}" 2>/dev/null || stat -f %z "${file}" 2>/dev/null`"

   esc_ref="`printf "%s" "${ref}" | sed "s/'/''/g"`"
   printf "INSERT INTO _seen (source_id, relpath) VALUES (%s, '%s');\n" "${source_id}" "${esc_ref}" >> "${delfile}"

   if search::add::location_is_newer "${dbpath}" "${source_id}" "${ref}" "${mtime_ns:-0}"
   then
      return 0
   fi

   r_make_tmp
   bodyfile="${RVAL}"
   {
      [ -n "${summary}" ] && printf '%s\n\n' "${summary}"
      search::add::strip_frontmatter "${file}"
   } > "${bodyfile}"

   sha="`{ printf '%s\n' "${title}"; printf '%s\n' "${keywords}"; cat "${bodyfile}"; } | sha256sum | cut -d' ' -f1`"
   if [ -z "${sha}" ]
   then
      rm -f "${bodyfile}"
      log_warning "Could not hash \"${file}\", skipping"
      return 0
   fi

   search::add::emit_document "${dbpath}" "${source_id}" "howto" \
      "${ref}" "${file}" "${sha}" "${title}" "${bodyfile}" \
      "${mtime_ns:-0}" "${size:-0}" "${chunk_title}"

   rm -f "${bodyfile}"
}


#
# Index the howto brain store: one document per howto markdown file.
#
# howto/**/*.md are stubs. The real text comes from brain_url (file:) when it
# is allowed and present, else from the cached notes mirror, else the stub
# itself. TOC.md supplies titles; the brain/id chain is kept as the location
# ref so a hit maps back to the howto title.
#
search::add::index_brains()
{
   log_entry "search::add::index_brains" "$@"

   local dbpath="$1"
   local sqlfile="$2"
   local delfile="$3"
   local store="$4"
   local brain_filter="$5"
   local repo="$6"
   local visibility="$7"

   if [ ! -d "${store}" ]
   then
      log_warning "No brain store at \"${store}\""
      return 0
   fi

   local braindir
   local brain
   local source_id
   local found
   local tocfile
   local stub
   local candidate
   local notes
   local content
   local bodyfile
   local fields
   local brain_id
   local keywords
   local summary
   local url
   local allow
   local allow_http
   local topic
   local member
   local title
   local chunk_title
   local base
   local ref
   local esc_ref
   local sha
   local mtime_ns
   local size
   local -A toc_title

   found=0

   for braindir in "${store}"/*
   do
      [ -d "${braindir}/howto" ] || continue

      r_canonicalize_path "${braindir}"
      braindir="${RVAL}"
      r_basename "${braindir}"
      brain="${RVAL}"

      if [ -n "${brain_filter}" ] && [ "${brain}" != "${brain_filter}" ]
      then
         continue
      fi
      found=1

      source_id="`search::add::source_id "${dbpath}" "brain" "${braindir}" "${braindir}" "${repo}" "${visibility}"`"
      if [ -z "${source_id}" ]
      then
         log_warning "Could not register brain source \"${braindir}\""
         continue
      fi

      printf "INSERT INTO _scanned (source_id) VALUES (%s);\n" "${source_id}" >> "${delfile}"

      toc_title=()
      tocfile="${braindir}/TOC.md"
      if [ -f "${tocfile}" ]
      then
         while IFS=$'\t' read -r key value
         do
            [ -n "${key}" ] && toc_title["${key}"]="${value}"
         done < <(awk -F'|' '
            /^[[:space:]]*\|/ {
               if ($0 ~ /^[[:space:]]*\|[[:space:]]*-/) next
               id=$2; ti=$3
               gsub(/^[ \t]+|[ \t]+$/, "", id)
               gsub(/^[ \t]+|[ \t]+$/, "", ti)
               if (id == "ID" || id == "") next
               printf "%s\t%s\n", id, ti
            }' "${tocfile}")
      fi

      while IFS= read -r stub
      do
         [ -f "${stub}" ] || continue

         fields="`search::add::howto_fields "${stub}"`"
         IFS=$'\037' read -r brain_id keywords summary url allow allow_http topic member <<< "${fields}"

         content=""
         if [ "${allow}" != "NO" ] && [ "${url#file://}" != "${url}" ]
         then
            candidate="${url#file://}"
            [ -f "${candidate}" ] && content="${candidate}"
         fi

         #
         # Remote (http:) bodies are never fetched here; use the cached notes
         # mirror if there is one. Fetching is a later, explicit --deep step.
         #
         if [ -z "${content}" ] && [ -n "${brain_id}" ]
         then
            if [ "${stub##*/}" = "index.md" ]
            then
               notes="${braindir}/notes/${brain_id}/index.md"
            else
               notes="${braindir}/notes/${brain_id}.md"
            fi
            [ -f "${notes}" ] && content="${notes}"
         fi

         r_make_tmp
         bodyfile="${RVAL}"

         if [ -n "${content}" ]
         then
            search::add::strip_frontmatter "${content}" > "${bodyfile}"
         fi

         title="${toc_title[${brain_id}]:-}"
         if [ -z "${title}" ]
         then
            base="${brain_id%/*}"
            if [ "${base}" != "${brain_id}" ] && [ -n "${toc_title[${base}]:-}" ]
            then
               title="${toc_title[${base}]} / ${brain_id##*/}"
            fi
         fi
         if [ -z "${title}" ] && [ -s "${bodyfile}" ]
         then
            title="`search::add::first_heading "${bodyfile}"`"
         fi
         if [ -z "${title}" ]
         then
            title="${member:-${topic:-${brain_id}}}"
         fi

         #
         # No local/cached body: add the metadata only, never the stub's
         # "Remote howto note" pointer boilerplate.
         #
         if [ ! -s "${bodyfile}" ]
         then
            {
               printf '%s\n\n' "${title}"
               [ -n "${summary}" ] && printf '%s\n\n' "${summary}"
               [ -n "${keywords}" ] && printf 'Keywords: %s\n\n' "${keywords}"
               [ -n "${brain_id}" ] && printf 'ID: %s\n' "${brain_id}"
            } > "${bodyfile}"
         fi

         chunk_title="${title}"
         if [ -n "${keywords}" ]
         then
            chunk_title="${chunk_title} ${keywords}"
         fi

         ref="${brain}/${brain_id}"
         [ "${ref}" = "${brain}/" ] && ref="${brain}/${stub##*/}"

         mtime_ns=0
         size=0
         if [ -n "${content}" ]
         then
            mtime_ns="`stat -c %Y "${content}" 2>/dev/null || stat -f %m "${content}" 2>/dev/null`"
            size="`stat -c %s "${content}" 2>/dev/null || stat -f %z "${content}" 2>/dev/null`"
         fi

         esc_ref="`printf "%s" "${ref}" | sed "s/'/''/g"`"
         printf "INSERT INTO _seen (source_id, relpath) VALUES (%s, '%s');\n" "${source_id}" "${esc_ref}" >> "${delfile}"

         if [ "${mtime_ns:-0}" -gt 0 ] \
            && search::add::location_is_newer "${dbpath}" "${source_id}" "${ref}" "${mtime_ns:-0}"
         then
            rm -f "${bodyfile}"
            .continue
         fi

         sha="`{ printf '%s\n' "${chunk_title}"; cat "${bodyfile}"; } | sha256sum | cut -d' ' -f1`"

         search::add::emit_document "${dbpath}" "${source_id}" "howto" \
            "${ref}" "${stub}" "${sha}" "${title}" "${bodyfile}" \
            "${mtime_ns:-0}" "${size:-0}" "${chunk_title}" >> "${sqlfile}"

         rm -f "${bodyfile}"
      done < <(find "${braindir}/howto" -type f -name '*.md')
   done

   if [ -n "${brain_filter}" ] && [ "${found}" -eq 0 ]
   then
      fail "No brain named \"${brain_filter}\" in \"${store}\""
   fi
}

search::add::create_schema()
{
   log_entry "search::add::create_schema" "$@"

   local dbpath="$1"
   local schema

   schema="`cat <<'EOF'
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS sources (
   id INTEGER PRIMARY KEY,
   kind TEXT, name TEXT, root TEXT,
   repo TEXT, visibility TEXT DEFAULT 'global',
   last_commit TEXT, state_hash TEXT, updated_at TEXT,
   UNIQUE(kind, root));
CREATE INDEX IF NOT EXISTS sources_visibility_repo
   ON sources (visibility, repo);
CREATE TABLE IF NOT EXISTS docs (
   id INTEGER PRIMARY KEY,
   sha TEXT UNIQUE, title TEXT, kind TEXT, updated_at TEXT);
CREATE TABLE IF NOT EXISTS chunks (
   id INTEGER PRIMARY KEY,
   doc_id INTEGER, ordinal INTEGER, title TEXT, text TEXT,
   UNIQUE(doc_id, ordinal));
CREATE VIRTUAL TABLE IF NOT EXISTS docs_fts USING fts5(
   title, text, content='chunks', content_rowid='id');
CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN
   INSERT INTO docs_fts (rowid, title, text)
      VALUES (new.id, new.title, new.text);
END;
CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
   INSERT INTO docs_fts (docs_fts, rowid, title, text)
      VALUES ('delete', old.id, old.title, old.text);
END;
CREATE TRIGGER IF NOT EXISTS chunks_au AFTER UPDATE ON chunks BEGIN
   INSERT INTO docs_fts (docs_fts, rowid, title, text)
      VALUES ('delete', old.id, old.title, old.text);
   INSERT INTO docs_fts (rowid, title, text)
      VALUES (new.id, new.title, new.text);
END;
CREATE TABLE IF NOT EXISTS locations (
   id INTEGER PRIMARY KEY,
   doc_id INTEGER, source_id INTEGER,
   origin TEXT, ref TEXT, relpath TEXT,
   mtime_ns INTEGER, size INTEGER,
   UNIQUE(doc_id, source_id, relpath));
CREATE TABLE IF NOT EXISTS aliases (
   old_key TEXT PRIMARY KEY, doc_id INTEGER);
CREATE TABLE IF NOT EXISTS chunk_vectors (
   chunk_id INTEGER PRIMARY KEY,
   model TEXT, dim INTEGER, vec TEXT);
CREATE TABLE IF NOT EXISTS meta (
   key TEXT PRIMARY KEY, value TEXT);
EOF
`"

   printf "%s\n" "${schema}" | sqlite3 "${dbpath}" >/dev/null \
      || fail "Could not create schema in \"${dbpath}\""
   sqlite3 "${dbpath}" "INSERT INTO meta (key, value) VALUES ('schema_version', '${MULLE__SEARCH_SCHEMA_VERSION}') ON CONFLICT(key) DO UPDATE SET value = excluded.value WHERE value != excluded.value;" >/dev/null \
      || fail "Could not record schema version in \"${dbpath}\""
}


search::add::do()
{
   log_entry "search::add::do" "$@"

   local dbpath
   local rebuild="NO"
   local dryrun="NO"
   local vector_warning="YES"
   local brains="NO"
   local brains_all="NO"
   local brain
   local braindir
   local dirs
   local docs_dirs
   local docs_all="NO"
   local repo
   local visibility
   local kind
   local ref_override
   local title_override
   local all_global

   dirs=""
   docs_dirs=""
   repo=""
   visibility=""
   kind="dox"
   ref_override=""
   title_override=""
   brain=""
   all_global="NO"

   while [ "$#" -ne 0 ]
   do
      case "$1" in
         -h*|--help|help)
            search::add::usage
         ;;

         --db)
            [ "$#" -eq 1 ] && search::add::usage "Missing argument to \"$1\""
            shift
            dbpath="$1"
         ;;

         --repo)
            [ "$#" -eq 1 ] && search::add::usage "Missing argument to \"$1\""
            shift
            repo="$1"
            visibility="repo"
         ;;

         --global)
            visibility="global"
            all_global="YES"
         ;;

         --kind)
            [ "$#" -eq 1 ] && search::add::usage "Missing argument to \"$1\""
            shift
            kind="$1"
         ;;

         --docs-dir)
            [ "$#" -eq 1 ] && search::add::usage "Missing argument to \"$1\""
            shift
            r_add_line "${docs_dirs}" "$1"
            docs_dirs="${RVAL}"
         ;;

         --all)
            docs_all="YES"
         ;;

         --ref)
            [ "$#" -eq 1 ] && search::add::usage "Missing argument to \"$1\""
            shift
            ref_override="$1"
         ;;

         --title)
            [ "$#" -eq 1 ] && search::add::usage "Missing argument to \"$1\""
            shift
            title_override="$1"
         ;;

         --brain)
            [ "$#" -eq 1 ] && search::add::usage "Missing argument to \"$1\""
            shift
            brain="$1"
            brains="YES"
         ;;

         --brains)
            brains="YES"
            brains_all="YES"
         ;;

         --brains-dir)
            [ "$#" -eq 1 ] && search::add::usage "Missing argument to \"$1\""
            shift
            braindir="$1"
            brains="YES"
         ;;

         --rebuild)
            rebuild="YES"
         ;;

         --dry-run)
            dryrun="YES"
         ;;

         --no-vector-warning)
            vector_warning="NO"
         ;;

         --)
            shift
            while [ "$#" -ne 0 ]
            do
               r_add_line "${dirs}" "$1"
               dirs="${RVAL}"
               shift
            done
            break
         ;;

         -*)
            search::add::usage "Unknown option \"$1\""
         ;;

         *)
            r_add_line "${dirs}" "$1"
            dirs="${RVAL}"
         ;;
      esac

      shift
   done

   case "${kind}" in
      dox|api|howto)
      ;;

      *)
         search::add::usage "Unknown kind \"${kind}\""
      ;;
   esac

   if [ -n "${repo}" ] && [ "${all_global}" = "YES" ]
   then
      search::add::usage "Use either --repo or --global"
   fi

   if [ -n "${brain}" ] && [ "${brains_all}" = "YES" ]
   then
      search::add::usage "Use either --brain or --brains"
   fi

   if [ "${brains}" = "YES" ] && [ "${kind}" != "dox" ]
   then
      search::add::usage "--kind is only valid for file input"
   fi

   if [ -n "${ref_override}${title_override}" ] && [ "${kind}" != "api" ]
   then
      search::add::usage "--ref and --title require --kind api"
   fi

   if [ -n "${docs_dirs}" ] && [ "${kind}" != "dox" ]
   then
      search::add::usage "--docs-dir requires --kind docs"
   fi

   if [ -z "${visibility}" ]
   then
      if [ -n "${repo}" ]
      then
         visibility="repo"
      else
         visibility="global"
      fi
   fi

   if [ -z "${dbpath}" ]
   then
      search::default_db_path
      dbpath="${RVAL}"
   fi

   if ! command -v sqlite3 >/dev/null 2>&1
   then
      fail "sqlite3 not found in PATH"
   fi

   local dir
   local ndirs

   if [ -z "${dirs}" ] && [ "${brains}" != "YES" ]
   then
      dirs="${PWD}"
   fi

   ndirs=0
   if [ -n "${dirs}" ]
   then
      ndirs="`printf '%s\n' "${dirs}" | awk 'NF { n++ } END { print n + 0 }'`"
   fi

   if [ "${kind}" = "api" ] && [ "${ndirs}" -gt 1 ] && [ -n "${ref_override}${title_override}" ]
   then
      search::add::usage "--ref and --title require a single API file"
   fi

   if [ "${docs_all}" = "YES" ] && [ -n "${docs_dirs}" ]
   then
      search::add::usage "--all and --docs-dir are mutually exclusive"
   fi

   if [ "${brains}" = "YES" ]
   then
      if [ -z "${braindir}" ]
      then
         search::default_brain_store
         braindir="${RVAL}"
      fi
   fi

   if [ "${rebuild}" = "YES" ]
   then
      if [ "${dryrun}" = "YES" ]
      then
         log_info "Would delete \"${dbpath}\""
      else
         exekutor rm -f "${dbpath}"
      fi
   fi

   r_mkdir_parent_if_missing "${dbpath}"

   #
   # Serialize writers across projects; readers (query) are unaffected (WAL).
   #
   if command -v flock >/dev/null 2>&1
   then
      exec 9>"${dbpath}.lock"
      flock -x 9
   fi

   #
   # The database is a cache, but its schema is not free to change silently.
   # Older or incompatible schemas require an explicit rebuild.
   #
   if [ -f "${dbpath}" ]
   then
      local existing_version

      existing_version="`sqlite3 "${dbpath}" "SELECT value FROM meta WHERE key = 'schema_version';" 2>/dev/null`"
      if [ -n "${existing_version}" ] && [ "${existing_version}" != "${MULLE__SEARCH_SCHEMA_VERSION}" ]
      then
         fail "Database \"${dbpath}\" has schema ${existing_version}, need ${MULLE__SEARCH_SCHEMA_VERSION}. Run \"${MULLE_USAGE_NAME} add --rebuild\"."
      fi
   fi

   if [ "${dryrun}" = "YES" ]
   then
      log_info "Would add to \"${dbpath}\""
      .foreachline dir in ${dirs}
      .do
         log_info "  ${dir}"
      .done
      if [ "${brains}" = "YES" ]
      then
         log_info "  brain store: ${braindir}${brain:+ (${brain})}"
      fi
      return 0
   fi

   search::add::create_schema "${dbpath}"

   #
   # Load existing content hashes once, so emit_document skips re-chunking
   # without a sqlite3 round-trip per document.
   #
   local -A MULLE__SEARCH_SEEN_SHAS
   local _sha

   while IFS= read -r _sha
   do
      [ -n "${_sha}" ] && MULLE__SEARCH_SEEN_SHAS[$_sha]="1"
   done < <(sqlite3 "${dbpath}" "SELECT sha FROM docs;")

   local source_id
   local source_name
   local sqlfile
   local delfile
   local count
   local dir
   local ref
   local esc_ref
   local relpath
   local esc_relpath
   local docs_dir
   local file
   local include
   local mtime_ns
   local size
   local api_ref
   local brain_name
   local howto_manifest
   local howto_root

   count=0
   r_make_tmp
   sqlfile="${RVAL}"
   r_make_tmp
   delfile="${RVAL}"

   cat > "${delfile}" <<'EOF'
CREATE TEMP TABLE IF NOT EXISTS _scanned (source_id INTEGER);
CREATE TEMP TABLE IF NOT EXISTS _seen (source_id INTEGER, relpath TEXT);
EOF

   .foreachline dir in ${dirs}
   .do
      r_canonicalize_path "${dir}"
      dir="${RVAL}"

      if [ -f "${dir}" ]
      then
         if [ "${kind}" = "api" ]
         then
            if [ -n "${repo}" ]
            then
               source_name="${repo}"
            else
               r_basename "${dir}"
               source_name="${RVAL}"
            fi

            source_id="`search::add::source_id "${dbpath}" "api" "${source_name}" "${dir}" "${repo}" "${visibility}"`"
            if [ -z "${source_id}" ]
            then
               log_warning "Could not register API source \"${dir}\""
               .continue
            fi

            api_ref=""
            if [ -z "${repo}" ]
            then
               r_basename "${dir}"
               api_ref="${RVAL}"
               if [ "${api_ref}" = "index.md" ]
               then
                  r_dirname "${dir}"
                  r_basename "${RVAL}"
                  api_ref="${RVAL}"
               else
                  api_ref="${api_ref%.md}"
               fi
            fi

            printf "INSERT INTO _scanned (source_id) VALUES (%s);\n" "${source_id}" >> "${delfile}"
            search::add::index_api_file "${dbpath}" "${delfile}" "${source_id}" \
               "${repo}" "${dir}" "${ref_override}" "${title_override}" "${api_ref}" >> "${sqlfile}"
            count=$(( count + 1 ))
            .continue
         fi

         if [ "${kind}" = "howto" ]
         then
            r_dirname "${dir}"
            howto_root="${RVAL}"
            howto_manifest="${howto_root}/BRAIN.md"
            brain_name="`search::add::howto_manifest_value "${howto_manifest}" brain`"

            if [ -n "${brain_name}" ]
            then
               source_name="${brain_name}"
            else
               r_basename "${dir}"
               source_name="${RVAL}"
            fi

            source_id="`search::add::source_id "${dbpath}" "howto" "${source_name}" "${howto_root}" "${repo}" "${visibility}"`"
            if [ -z "${source_id}" ]
            then
               log_warning "Could not register howto source \"${dir}\""
               .continue
            fi

            printf "INSERT INTO _scanned (source_id) VALUES (%s);\n" "${source_id}" >> "${delfile}"
            search::add::index_howto_file "${dbpath}" "${delfile}" "${source_id}" \
               "${howto_root}" "${brain_name}" "${dir}" >> "${sqlfile}"
            count=$(( count + 1 ))
            .continue
         fi

         case "/${dir}/" in
            */api/*)
               fail "API file \"${dir}\" must be added with --kind api"
            ;;
         esac

         r_basename "${dir}"
         source_name="${RVAL}"

         source_id="`search::add::source_id "${dbpath}" "file" "${source_name}" "${dir}" "${repo}" "${visibility}"`"
         if [ -z "${source_id}" ]
         then
            log_warning "Could not register source \"${dir}\""
            .continue
         fi

         ref="${ref_override:-${source_name}}"
         esc_ref="`printf "%s" "${ref}" | sed "s/'/''/g"`"

         printf "INSERT INTO _scanned (source_id) VALUES (%s);\n" "${source_id}" >> "${delfile}"
         printf "INSERT INTO _seen (source_id, relpath) VALUES (%s, '%s');\n" "${source_id}" "${esc_ref}" >> "${delfile}"

         mtime_ns="`stat -c %Y "${dir}" 2>/dev/null || stat -f %m "${dir}" 2>/dev/null`"
         size="`stat -c %s "${dir}" 2>/dev/null || stat -f %z "${dir}" 2>/dev/null`"

         search::add::emit_doc_sql "${dbpath}" "${source_id}" "dox" "${ref}" "${dir}" "${mtime_ns:-0}" "${size:-0}" >> "${sqlfile}"
         count=$(( count + 1 ))
         .continue
      fi

      if [ ! -d "${dir}" ]
      then
         log_warning "Not a directory: \"${dir}\""
         .continue
      fi

      if [ "${kind}" = "api" ]
      then
         if [ -n "${ref_override}${title_override}" ]
         then
            search::add::usage "--ref and --title require a single API file"
         fi

         if [ -n "${repo}" ]
         then
            source_name="${repo}"
         else
            r_basename "${dir}"
            source_name="${RVAL}"
         fi

         source_id="`search::add::source_id "${dbpath}" "api" "${source_name}" "${dir}" "${repo}" "${visibility}"`"
         if [ -z "${source_id}" ]
         then
            log_warning "Could not register API source \"${dir}\""
            .continue
         fi

         printf "INSERT INTO _scanned (source_id) VALUES (%s);\n" "${source_id}" >> "${delfile}"

         while IFS= read -r file
         do
            [ -f "${file}" ] || continue

            r_relative_path_between "${file}" "${dir}"
            relpath="${RVAL}"
            case "${relpath}" in
               index.md)
                  r_basename "${dir}"
                  api_ref="${RVAL}"
               ;;

               */index.md)
                  api_ref="${relpath%/index.md}"
               ;;

               *.md)
                  api_ref="${relpath%.md}"
               ;;

               *)
                  api_ref="${relpath}"
               ;;
            esac

            search::add::index_api_file "${dbpath}" "${delfile}" "${source_id}" \
               "${repo}" "${file}" "" "" "${api_ref}" >> "${sqlfile}"
            count=$(( count + 1 ))
         done < <(
            find "${dir}" \
               -type d \( -name .git -o -name .mulle -o -name node_modules \
                          -o -name build -o -name dependency -o -name stash \) -prune -o \
               -type f -name '*.md' -print
         )
         .continue
      fi

      if [ "${kind}" = "howto" ]
      then
         howto_root="${dir}"
         howto_manifest="${dir}/BRAIN.md"
         if [ -d "${dir}/howto" ] && [ -f "${howto_manifest}" ]
         then
            howto_root="${dir}/howto"
         fi

         brain_name="`search::add::howto_manifest_value "${howto_manifest}" brain`"
         if [ -n "${brain_name}" ]
         then
            source_name="${brain_name}"
         else
            r_basename "${howto_root}"
            source_name="${RVAL}"
         fi

         source_id="`search::add::source_id "${dbpath}" "howto" "${source_name}" "${howto_root}" "${repo}" "${visibility}"`"
         if [ -z "${source_id}" ]
         then
            log_warning "Could not register howto source \"${dir}\""
            .continue
         fi

         printf "INSERT INTO _scanned (source_id) VALUES (%s);\n" "${source_id}" >> "${delfile}"

         while IFS= read -r file
         do
            [ -f "${file}" ] || continue

            r_basename "${file}"
            case "${RVAL}" in
               BRAIN.md|TOC.md|brain.md|toc.md)
                  continue
               ;;
            esac

            search::add::index_howto_file "${dbpath}" "${delfile}" "${source_id}" \
               "${howto_root}" "${brain_name}" "${file}" >> "${sqlfile}"
            count=$(( count + 1 ))
         done < <(
            find "${howto_root}" \
               -type d \( -name .git -o -name .mulle -o -name node_modules \
                          -o -name build -o -name dependency -o -name stash \
                          -o -name notes \) -prune -o \
               -type f -name '*.md' -print
         )
         .continue
      fi

      source_id="`search::add::source_id "${dbpath}" "dir" "${dir}" "${dir}" "${repo}" "${visibility}"`"
      if [ -z "${source_id}" ]
      then
         log_warning "Could not register source \"${dir}\""
         .continue
      fi

      printf "INSERT INTO _scanned (source_id) VALUES (%s);\n" "${source_id}" >> "${delfile}"

      if [ -n "${docs_dirs}" ]
      then
         .foreachline docs_dir in ${docs_dirs}
         .do
            case "${docs_dir}" in
               ''|/*|.|..|../*|*/../*)
                  fail "Invalid --docs-dir \"${docs_dir}\""
               ;;
            esac
         .done
      fi

      while IFS= read -r file
      do
         [ -f "${file}" ] || continue

         r_relative_path_between "${file}" "${dir}"
         relpath="${RVAL}"

         if [ -n "${docs_dirs}" ]
         then
            include="NO"
            for docs_dir in ${docs_dirs}
            do
               docs_dir="${docs_dir%/}"
               case "${relpath}" in
                  "${docs_dir}"/*)
                     include="YES"
                     break
                  ;;
               esac
            done
            [ "${include}" = "YES" ] || continue
         fi

         #
         # API docs are indexed explicitly as kind "api". Never duplicate
         # them as regular docs, even when an API tree lives below a docs dir.
         #
         case "/${relpath}/" in
            */api/*)
               continue
            ;;
         esac

         esc_relpath="`printf "%s" "${relpath}" | sed "s/'/''/g"`"

         printf "INSERT INTO _seen (source_id, relpath) VALUES (%s, '%s');\n" "${source_id}" "${esc_relpath}" >> "${delfile}"

         mtime_ns="`stat -c %Y "${file}" 2>/dev/null || stat -f %m "${file}" 2>/dev/null`"
         size="`stat -c %s "${file}" 2>/dev/null || stat -f %z "${file}" 2>/dev/null`"

         search::add::emit_doc_sql "${dbpath}" "${source_id}" "dox" "${relpath}" "${file}" "${mtime_ns:-0}" "${size:-0}" >> "${sqlfile}"
         count=$(( count + 1 ))
      done < <(
         if [ "${docs_all}" = "YES" ]
         then
            find "${dir}" \
               -type d \( -name .git -o -name .mulle -o -name node_modules \
                          -o -name build -o -name dependency -o -name stash \) -prune -o \
               -type f -name '*.md' -print
         elif [ -n "${docs_dirs}" ]
         then
            find "${dir}" -type f -name '*.md'
         else
            find "${dir}" -type f \( -path "${dir}/README.md" -o -path "${dir}/dox/*.md" \)
         fi
      )
   .done

   if [ "${brains}" = "YES" ]
   then
      search::add::index_brains "${dbpath}" "${sqlfile}" "${delfile}" "${braindir}" \
         "${brain}" "${repo}" "${visibility}"
   fi

   if [ -s "${sqlfile}" ] && grep -q 'INSERT OR IGNORE INTO chunks' "${sqlfile}"
   then
      local vector_count

      vector_count="`sqlite3 "${dbpath}" \
         "SELECT count(*) FROM chunk_vectors;" 2>/dev/null`"
      if [ "${vector_warning}" = "YES" ] \
         && [ -n "${vector_count}" ] \
         && [ "${vector_count}" -gt 0 ]
      then
         log_warning "Database \"${dbpath}\" has ${vector_count} vector(s); new chunks are not embedded. Run \"${MULLE_USAGE_NAME} index\" to add them."
      fi
   fi

   if [ -s "${sqlfile}" ]
   then
      sqlite3 "${dbpath}" < "${sqlfile}" || fail "Adding failed"
   fi
   exekutor rm -f "${sqlfile}"

   #
   # Prune: drop locations of scanned sources that are gone, then any docs
   # and chunks left without a location (triggers keep docs_fts in sync).
   #
   cat >> "${delfile}" <<'EOF'
CREATE INDEX IF NOT EXISTS _seen_ix ON _seen (source_id, relpath);
DELETE FROM locations
   WHERE source_id IN (SELECT source_id FROM _scanned)
     AND NOT EXISTS (SELECT 1 FROM _seen s
                      WHERE s.source_id = locations.source_id
                        AND s.relpath = locations.relpath);
DELETE FROM locations
   WHERE doc_id IN (SELECT id FROM docs WHERE kind = 'dox')
     AND (relpath LIKE '%/api/%' OR relpath LIKE 'api/%');
DELETE FROM docs WHERE id NOT IN (SELECT doc_id FROM locations);
DELETE FROM chunks WHERE doc_id NOT IN (SELECT id FROM docs);
DELETE FROM chunk_vectors WHERE chunk_id NOT IN (SELECT id FROM chunks);
EOF
   sqlite3 "${dbpath}" < "${delfile}" || fail "Pruning failed"
   exekutor rm -f "${delfile}"

   if [ "${count}" -gt 0 ]
   then
      log_fluff "Added ${count} file(s) to \"${dbpath}\""
   else
      log_verbose "Added 0 file(s) to \"${dbpath}\""
   fi
}

###
###  MAIN
###
search::add::main()
{
   log_entry "search::add::main" "$@"

   search::add::do "$@"
}
