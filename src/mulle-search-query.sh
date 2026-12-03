# shellcheck shell=bash


MULLE__SEARCH_QUERY_SH="included"


if [ -z "${MULLE__SEARCH_COMMON_SH}" ]
then
   . "${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-common.sh"
fi


search::query::usage()
{
   [ "$#" -ne 0 ] && log_error "$*"

   include "usage"

   cat <<EOF >&2
Usage:
   ${MULLE_USAGE_NAME} query [options] <query>

   Search over the shared search database. With sqlite-vec and stored
   vectors, textual (BM25) and vector KNN retrieve independently and are fused
   with reciprocal rank fusion. Without vectors, this is textual search only.
   Results are one row per document; every matching chunk adds to the
   document score.

Options:
   --all           : ignore repo scope and search every source
   --api           : same as --kind api
   --db <path>     : database path (default: ~/.mulle/var/docsearch/index.db)
   --docs          : same as --kind docs
   --explain       : show score, chunks, and term hits per result
   --howto         : same as --kind howto
   --json          : machine-readable output (flat array)
   --kind <kind>   : restrict to howto, api, or docs (repeatable)
   --limit <n>     : maximum number of documents (default: 10)
   --model <name>  : embedding model (default: nomic-embed-text)
   --n <n>         : textual ranking candidates for fusion (default: 50)
   --no-rerank     : same as --textual
   --plain         : ungrouped pipe-separated output
   --repo <name>   : restrict to global sources plus this repo (repeatable)
   --textual       : skip vector search, use textual search only
   --url <url>     : Ollama base URL (default: http://localhost:11435)
   --vector-n <n>  : vector KNN candidates for fusion (default: 200)
   --              : end of options; the rest is the query

Without --repo, all sources are searched. Global sources are always included
when one or more --repo options are given. Options must precede the query.

Query terms are OR-ed by default. Prefix a term with "+" to require it and
with "-" to exclude it; quote phrases. An embedded "-" or "^" in a word
("multi-project") is an AND group. Uppercase AND/OR/NOT are also accepted.
Prefix a term with howto:, api:, or docs: to restrict its result kinds.
Prefixes are additive: "howto: api: memory" searches both kinds.

   Human output is a ranked list of kind:selector lines, e.g.
   howto:MulleAudio/debugger/mulle-audio. Use --json or --plain for scripts.

Environment:
   MULLE_SEARCH_SQLITE_VEC : path to the loadable sqlite-vec extension
   MULLE_SEARCH_VECTOR_N   : vector KNN candidates (default: 200)
EOF
   exit 1
}


#
# Parse a user query into an FTS5 match expression and an optional SQL
# predicate for Google-style required terms.
#
# Bare terms are OR-ed. A leading "+" requires a term; a leading "-" excludes
# one. Embedded "-" or "^" inside a word (multi-project, a^b) stays an AND
# group because the user typed one compound token, not two unrelated words.
# Quoted strings are passed through as FTS5 phrases. The second output field
# is a SQL fragment that enforces required terms without making optional
# terms mandatory; optional terms still contribute to BM25 ranking.
#
search::query::parse()
{
   log_entry "search::query::parse" "$@"

   local q="$1"

   printf '%s' "${q}" | awk '
      function fts_term(term, quoted,   out)
      {
         if (term == "")
         {
            return ""
         }
         if (quoted)
         {
            gsub(/"/, "\"\"", term)
            return "\"" term "\""
         }
         if (term ~ /^[[:alnum:]_]+$/)
         {
            return term
         }
         if (term ~ /^[[:alnum:]_]+\*$/)
         {
            return term
         }
         gsub(/"/, "\"\"", term)
         return "\"" term "\""
      }

      function term_expr(term, quoted,   n, parts, i, expr, part)
      {
         if (term == "")
         {
            return ""
         }
         if (quoted)
         {
            return fts_term(term, 1)
         }
         sub(/^\^+/, "", term)
         n = split(term, parts, /[-^]+/)
         expr = ""
         for (i = 1; i <= n; i++)
         {
            part = fts_term(parts[i], 0)
            if (part == "")
            {
               continue
            }
            if (expr != "")
            {
               expr = expr " AND "
            }
            expr = expr part
         }
         if (expr == "")
         {
            return ""
         }
         if (n > 1 && expr ~ / AND /)
         {
            return "(" expr ")"
         }
         return expr
      }

      function add_term(term, quoted, required, negative,   expr)
      {
         expr = term_expr(term, quoted)
         if (expr == "")
         {
            return
         }
         nt++
         terms[nt] = expr
         req[nt] = required
         neg[nt] = negative
         if (!negative)
         {
            last_positive = nt
         }
      }

      function add_kind(kind)
      {
         if (kind in kind_seen)
         {
            return
         }
         kind_seen[kind] = 1
         kind_names[++nk] = kind
      }

      function handle(tok, quoted,   required, negative, kind)
      {
         required = next_required
         negative = next_negative
         next_required = 0
         next_negative = 0

         if (!quoted)
         {
            if (tok ~ /^(howto|api|docs):/)
            {
               kind = substr(tok, 1, index(tok, ":") - 1)
               add_kind(kind)
               tok = substr(tok, index(tok, ":") + 1)
               if (tok == "")
               {
                  return
               }
            }
            if (tok == "+")
            {
               next_required = 1
               return
            }
            if (tok == "-")
            {
               next_negative = 1
               return
            }
            if (tok == "AND")
            {
               if (last_positive)
               {
                  req[last_positive] = 1
               }
               next_required = 1
               return
            }
            if (tok == "OR")
            {
               return
            }
            if (tok == "NOT")
            {
               next_negative = 1
               return
            }
            if (substr(tok, 1, 1) == "+")
            {
               required = 1
               tok = substr(tok, 2)
            }
            else if (substr(tok, 1, 1) == "-")
            {
               negative = 1
               tok = substr(tok, 2)
            }
         }
         else if (length(tok) > 1)
         {
            if (substr(tok, 1, 1) == "+")
            {
               required = 1
               tok = substr(tok, 2)
            }
            else if (substr(tok, 1, 1) == "-")
            {
               negative = 1
               tok = substr(tok, 2)
            }
         }
         if (tok == "")
         {
            return
         }
         add_term(tok, quoted, required, negative)
      }

      {
         line = $0
         n = length(line)
         tok = ""
         quoted = 0
         in_quote = 0
         for (i = 1; i <= n; i++)
         {
            c = substr(line, i, 1)
            if (c == "\"")
            {
               quoted = 1
               in_quote = !in_quote
               continue
            }
            if (!in_quote && (c == " " || c == "\t"))
            {
               if (tok != "" || quoted)
               {
                  handle(tok, quoted)
               }
               tok = ""
               quoted = 0
               continue
            }
            tok = tok c
         }
         if (tok != "" || quoted)
         {
            handle(tok, quoted)
         }
      }

      END {
         positives = ""
         negatives = ""
         required_sql = ""
         have_positive = 0
         for (i = 1; i <= nt; i++)
         {
            if (neg[i])
            {
               if (negatives != "")
               {
                  negatives = negatives " OR "
               }
               negatives = negatives terms[i]
               continue
            }
            if (positives != "")
            {
               positives = positives " OR "
            }
            positives = positives terms[i]
            have_positive = 1
         }

         if (!have_positive && negatives != "")
         {
            positives = negatives
            negatives = ""
         }
         if (positives == "")
         {
            printf "%s\t\n", "__mulle_search_no_terms__"
            exit
         }

         if (negatives != "")
         {
            match_expr = "(" positives ") NOT (" negatives ")"
         }
         else if (nt == 1)
         {
            match_expr = positives
         }
         else
         {
            match_expr = "(" positives ")"
         }

         quote = sprintf("%c", 39)
         for (i = 1; i <= nt; i++)
         {
            if (!neg[i] && req[i])
            {
               term = terms[i]
               gsub(sprintf("%c", 39), sprintf("%c%c", 39, 39), term)
               required_sql = required_sql " AND c.id IN (SELECT rowid FROM docs_fts WHERE docs_fts MATCH " quote term quote ")"
            }
         }

         kinds = ""
         for (i = 1; i <= nk; i++)
         {
            if (kinds != "")
            {
               kinds = kinds ","
            }
            kinds = kinds kind_names[i]
         }

         printf "%s\t%s\t%s\n", match_expr, required_sql, kinds
      }'
}


search::query::sanitize()
{
   log_entry "search::query::sanitize" "$@"

   search::query::parse "$@" | cut -f1
}


#
# Extract simple bare terms for --explain hit counts. Operators, prefixes,
# and punctuation are dropped; this is intentionally best effort.
#
search::query::r_explain_terms()
{
   log_entry "search::query::r_explain_terms" "$@"

   printf '%s' "$1" | awk '{
      for (i = 1; i <= NF; i++)
      {
         w = tolower($i)
         sub(/^(howto|api|docs):/, "", w)
         gsub(/^[+"]+/, "", w)
         sub(/^-+/, "", w)
         gsub(/[",.;:!?]+$/, "", w)
         if (w == "" || w == "and" || w == "or" || w == "not")
            continue
         if (w !~ /^[a-z0-9_][a-z0-9_-]*$/)
            continue
         if (seen[w]++)
            continue
         printf "%s%s", (n++ ? " " : ""), w
      }
   }'
}


#
# One row per document. Every matching chunk contributes to the document
# score, normalized by the document's total chunk count; the best-scoring
# chunk supplies the displayed snippet.
#
search::query::print_docs()
{
   log_entry "search::query::print_docs" "$@"

   local dbpath="$1"
   local escq="$2"
   local scorefile="$3"
   local mode="$4"
   local grouped="$5"
   local scoped="$6"
   local scope_sql="$7"
   local explain="$8"
   local explain_terms="$9"

   local canonical_relpath
   local explain_cols=""
   local explain_select=""
   local explain_setup=""
   local select_metrics=""
   local canonical_updated
   local canonical_source
   local has_visibility
   local result_cte
   local snip_lex
   local snip_vec

   has_visibility="`sqlite3 "${dbpath}" \
      "SELECT count(*) FROM pragma_table_info('sources') WHERE name = 'visibility';" 2>/dev/null`"

   #
   # Prefer a location in the requested repo, then a global location. Without
   # a scope keep the historical first-location choice.
   #
   if [ "${scoped}" = "YES" ]
   then
      canonical_relpath="(SELECT l2.relpath FROM locations l2
         JOIN sources s2 ON s2.id = l2.source_id
         WHERE l2.doc_id = d.id
         ORDER BY CASE
            WHEN s2.repo IN (SELECT repo FROM _scope) THEN 0
            WHEN s2.visibility = 'global' THEN 1
            ELSE 2 END, l2.id LIMIT 1)"
      canonical_updated="(SELECT datetime(l2.mtime_ns, 'unixepoch') FROM locations l2
         JOIN sources s2 ON s2.id = l2.source_id
         WHERE l2.doc_id = d.id
         ORDER BY CASE
            WHEN s2.repo IN (SELECT repo FROM _scope) THEN 0
            WHEN s2.visibility = 'global' THEN 1
            ELSE 2 END, l2.id LIMIT 1)"
      canonical_source="(SELECT CASE
            WHEN s2.visibility = 'global' THEN 'global'
            ELSE COALESCE(NULLIF(s2.repo, ''), s2.name) END
         FROM locations l2
         JOIN sources s2 ON s2.id = l2.source_id
         WHERE l2.doc_id = d.id
         ORDER BY CASE
            WHEN s2.repo IN (SELECT repo FROM _scope) THEN 0
            WHEN s2.visibility = 'global' THEN 1
            ELSE 2 END, l2.id LIMIT 1)"
   else
      canonical_relpath="(SELECT l2.relpath FROM locations l2
         WHERE l2.doc_id = d.id ORDER BY l2.id LIMIT 1)"
      canonical_updated="(SELECT datetime(l2.mtime_ns, 'unixepoch') FROM locations l2
         WHERE l2.doc_id = d.id ORDER BY l2.id LIMIT 1)"
      if [ "${has_visibility}" = "1" ]
      then
         canonical_source="(SELECT CASE
               WHEN s2.visibility = 'global' THEN 'global'
               ELSE COALESCE(NULLIF(s2.repo, ''), s2.name) END
            FROM locations l2
            JOIN sources s2 ON s2.id = l2.source_id
            WHERE l2.doc_id = d.id ORDER BY l2.id LIMIT 1)"
      else
         canonical_source="(SELECT s2.name
            FROM locations l2
            JOIN sources s2 ON s2.id = l2.source_id
            WHERE l2.doc_id = d.id ORDER BY l2.id LIMIT 1)"
      fi
   fi

   #
   # Lexical chunks get the FTS snippet (with match brackets). Chunks that
   # entered only through vector search have no FTS match, so they get a
   # plain text preview instead.
   #
   snip_lex="replace(replace(snippet(docs_fts, 1, '', '', '...', 30), char(10), ' '), char(13), ' ')"
   snip_vec="replace(replace(substr(c.text, 1, 300), char(10), ' '), char(13), ' ')"

   if [ "${explain}" = "YES" ]
   then
      explain_setup="CREATE TEMP TABLE _matchstats (doc_id INTEGER PRIMARY KEY, matching_chunks INTEGER);
INSERT INTO _matchstats
  SELECT c.doc_id, count(*)
    FROM docs_fts JOIN chunks c ON c.id = docs_fts.rowid
   WHERE docs_fts MATCH '${escq}'
   GROUP BY c.doc_id;"
      explain_cols=",
           COALESCE((SELECT m.matching_chunks FROM _matchstats m WHERE m.doc_id = s.doc_id), 0) AS matching_chunks,
           (SELECT count(*) FROM chunks cx WHERE cx.doc_id = s.doc_id) AS total_chunks"
      explain_select=" || char(31) || rank || char(31) || matching_chunks || char(31) || total_chunks || char(31) || COALESCE((SELECT group_concat(replace(replace(cy.text, char(10), ' '), char(13), ' '), ' ') FROM chunks cy WHERE cy.doc_id = results.doc_id), '')"
      select_metrics=", matching_chunks, total_chunks"
   fi

   result_cte="$(cat <<EOF
 WITH lex AS (
    SELECT s.doc_id, d.title, ${canonical_relpath} AS relpath,
           ${canonical_source} AS source,
           d.kind, ${canonical_updated} AS updated,
           ${snip_lex} AS snip, s.score AS rank${explain_cols}
      FROM _docscore s
      JOIN docs_fts ON docs_fts.rowid = s.chunk_id
      JOIN docs d ON d.id = s.doc_id
     WHERE s.lexical = 1 AND docs_fts MATCH '${escq}'
 ), vec AS (
    SELECT s.doc_id, d.title, ${canonical_relpath} AS relpath,
           ${canonical_source} AS source,
           d.kind, ${canonical_updated} AS updated,
           ${snip_vec} AS snip, s.score AS rank${explain_cols}
      FROM _docscore s
      JOIN chunks c ON c.id = s.chunk_id
      JOIN docs d ON d.id = s.doc_id
     WHERE s.lexical = 0
 ), results AS (
   SELECT * FROM lex
   UNION ALL
   SELECT * FROM vec
)
EOF
)"

    #
    # JSON stays a flat array. --plain keeps the historical pipe-separated
    # rows. Human output stays in relevance order so the best hit is first.
    #
   if [ "${mode}" = "json" ] || [ "${grouped}" = "NO" ]
   then
      {
         printf '%s\n' "${scope_sql}"
         cat <<EOF
${explain_setup}
EOF
         cat <<'EOF'
CREATE TEMP TABLE _docscore (
   doc_id INTEGER, chunk_id INTEGER, score REAL, lexical INTEGER);
EOF
         awk -F'\t' '{ printf "INSERT INTO _docscore (doc_id, chunk_id, score, lexical) VALUES (%s, %s, %s, %s);\n", $1, $2, $3, ($4 == "" ? 1 : $4) }' "${scorefile}"
         cat <<EOF
${result_cte}
SELECT title, relpath, kind, updated, snip, rank${select_metrics}
  FROM results
 ORDER BY rank DESC, doc_id;
EOF
      } | sqlite3 -cmd ".mode ${mode}" "${dbpath}"
      return 0
   fi

   {
      printf '%s\n' "${scope_sql}"
      cat <<EOF
${explain_setup}
EOF
      cat <<'EOF'
CREATE TEMP TABLE _docscore (
   doc_id INTEGER, chunk_id INTEGER, score REAL, lexical INTEGER);
EOF
      awk -F'\t' '{ printf "INSERT INTO _docscore (doc_id, chunk_id, score, lexical) VALUES (%s, %s, %s, %s);\n", $1, $2, $3, ($4 == "" ? 1 : $4) }' "${scorefile}"
       cat <<EOF
${result_cte}
SELECT
   kind || char(31) ||
   COALESCE(source, '') || char(31) ||
   COALESCE(relpath, '') || char(31) ||
   title || char(31) ||
   snip${explain_select} AS row
FROM results
ORDER BY rank DESC, doc_id;
EOF
   } | sqlite3 -cmd ".mode list" "${dbpath}" \
     | awk -F'\x1f' -v explain="${explain}" -v terms="${explain_terms}" '
        function term_hits(text, terms,    i, n, t, low, c, hits)
        {
           low = tolower(text);
           n = split(terms, t, " ");
           hits = "";
           for (i = 1; i <= n; i++)
           {
              if (t[i] == "")
                 continue;
              c = gsub(t[i], t[i], low);
              if (c > 0)
                 hits = hits (hits == "" ? "" : ",") t[i] ":" c;
           }
           return hits;
        }
        function emit_snippet(s,    cut, rest)
        {
           if (s == "")
              return;
           if (length(s) <= 100)
           {
              print "   " s;
              return;
           }
           cut = 100;
           while (cut > 0 && substr(s, cut, 1) != " ")
              cut--;
           if (cut == 0)
              cut = 100;
           rest = substr(s, cut + 1);
           sub(/^ +/, "", rest);
           if (length(rest) > 100)
              rest = substr(rest, 1, 97) "...";
           print "   " substr(s, 1, cut - 1);
           if (rest != "")
              print "   " rest;
        }
        {
           kind = $1;
           source = $2;
           relpath = $3;
           title = $4;
           snip = $5;
           rank = $6;
           matching = $7;
           total = $8;
           doctext = $9;

           if (kind == "dox")
              kind = "docs";
           if (source == "")
              source = "unknown";

           if (relpath != "")
              label = relpath;
           else
              label = title;
           if (label == "")
              label = "(untitled)";

           if (kind == "howto")
              selector = "howto:" label;
           else if (kind == "api")
              selector = "api:" label;
           else if (kind == "docs")
              selector = "docs:" source ":" label;
           else
              selector = kind ":" source ":" label;

           gsub(/[[:space:]]+/, " ", snip);
           sub(/^ /, "", snip);
           sub(/ $/, "", snip);
           sub(/^\.\.\. ?/, "", snip);
           sub(/ ?\.\.\.$/, "", snip);
           if (length(snip) > 200)
              snip = substr(snip, 1, 197) "...";

           if (n++ > 0)
              print "";
           printf "%s\n", selector;
           if (explain == "YES")
           {
              metrics = "   score=" sprintf("%.6g", rank) \
                 " raw=" sprintf("%.6g", total > 0 ? rank * total : rank) \
                 " chunks=" matching "/" total;
              if (total > 0)
                 metrics = metrics " (" sprintf("%.0f", 100 * matching / total) "%)";
              hits = term_hits(doctext, terms);
              if (hits != "")
                 metrics = metrics " hits=" hits;
              print metrics;
           }
           emit_snippet(snip);
        }
        END {
           if (n == 0)
              print "No matches.";
        }'
}


search::query::run_bm25()
{
   log_entry "search::query::run_bm25" "$@"

   local dbpath="$1"
   local escq="$2"
   local limit="$3"
   local mode="$4"
   local grouped="$5"
   local scoped="$6"
   local scope_sql="$7"
   local scope_predicate="$8"
   local required_predicate="$9"
   local explain="${10}"
   local explain_terms="${11}"

   local matches
   local scorefile

   r_make_tmp; matches="${RVAL}"
   r_make_tmp; scorefile="${RVAL}"

   sqlite3 -separator $'\t' "${dbpath}" \
      "${scope_sql}
       SELECT c.id, c.doc_id, bm25(docs_fts, 10.0, 1.0) AS rank,
              (SELECT count(*) FROM chunks ct WHERE ct.doc_id = c.doc_id) AS total_chunks
         FROM docs_fts JOIN chunks c ON c.id = docs_fts.rowid
        WHERE docs_fts MATCH '${escq}'
          ${required_predicate}
          ${scope_predicate}
        ORDER BY rank;" > "${matches}"

   if [ ! -s "${matches}" ]
   then
      exekutor rm -f "${matches}" "${scorefile}"
      return 0
   fi

   #
   # Multiple matching chunks add to the document score; the lowest bm25
   # chunk supplies the snippet. Normalize by the document's total chunk
   # count so long documents do not win by having more chunks.
   #
   awk -F'\t' '
      {
         doc = $2;
         total[doc] = $4;
         score[doc] -= $3;
         if (!(doc in best) || $3 + 0 < best_rank[doc] + 0 \
             || ($3 + 0 == best_rank[doc] + 0 && $1 + 0 < best_chunk[doc] + 0))
         {
            best[doc] = 1;
            best_chunk[doc] = $1;
            best_rank[doc] = $3;
         }
      }
      END {
         for (doc in score)
         {
            printf "%s\t%s\t%.9f\n", doc, best_chunk[doc], \
               (total[doc] > 0 ? score[doc] / total[doc] : score[doc]);
         }
      }' "${matches}" \
      | LC_ALL=C sort -t$'\t' -k3,3gr \
      | head -n "${limit}" > "${scorefile}"

   search::query::print_docs "${dbpath}" "${escq}" "${scorefile}" "${mode}" "${grouped}" "${scoped}" "${scope_sql}" "${explain}" "${explain_terms}"

   exekutor rm -f "${matches}" "${scorefile}"
}


#
# BM25 top-N, then a cosine rerank of those candidates against the embedded
# query, fused by reciprocal rank fusion:
#
#    rrf(c) = 1 / (k + bm25_rank(c)) + 1 / (k + cosine_rank(c))
#
# Chunks without a vector keep a BM25-only contribution. Chunk scores are
# summed per document and normalized by the document's total chunk count; the
# document prints once.
#
search::query::run_rerank()
{
   log_entry "search::query::run_rerank" "$@"

   local dbpath="$1"
   local query="$2"
   local escq="$3"
   local limit="$4"
   local n="$5"
   local model="$6"
   local url="$7"
   local mode="$8"
   local grouped="$9"
   local scoped="${10}"
   local scope_sql="${11}"
   local scope_predicate="${12}"
   local required_predicate="${13}"
   local explain="${14}"
   local explain_terms="${15}"

   local esc_model

   esc_model="`printf '%s' "${model}" | sed "s/'/''/g"`"

   local candfile
   local docmap
   local pairs
   local dotfile
   local bmrank
   local cosrank
   local fused
   local docfinal

   r_make_tmp; candfile="${RVAL}"
   r_make_tmp; docmap="${RVAL}"
   r_make_tmp; pairs="${RVAL}"
   r_make_tmp; dotfile="${RVAL}"
   r_make_tmp; bmrank="${RVAL}"
   r_make_tmp; cosrank="${RVAL}"
   r_make_tmp; fused="${RVAL}"
   r_make_tmp; docfinal="${RVAL}"

   sqlite3 -separator $'\t' "${dbpath}" \
      "${scope_sql}
       SELECT c.id, c.doc_id, bm25(docs_fts, 10.0, 1.0) AS rank,
              (SELECT count(*) FROM chunks ct WHERE ct.doc_id = c.doc_id) AS total_chunks
         FROM docs_fts JOIN chunks c ON c.id = docs_fts.rowid
        WHERE docs_fts MATCH '${escq}'
          ${required_predicate}
          ${scope_predicate}
        ORDER BY rank LIMIT ${n};" > "${candfile}"

   if [ ! -s "${candfile}" ]
   then
      exekutor rm -f "${candfile}" "${docmap}" "${pairs}" "${dotfile}" \
         "${bmrank}" "${cosrank}" "${fused}" "${docfinal}"
      return 0
   fi

   awk -F'\t' '{ print $1 "\t" $2 "\t" $4 }' "${candfile}" > "${docmap}"

   local payload
   local response
   local qvec

   payload="`jq -nc --arg m "${model}" --arg q "${query}" '{model: $m, input: [$q]}'`"
   response="`printf '%s' "${payload}" | curl -sS --max-time 60 \
                  -H 'Content-Type: application/json' \
                  --data-binary @- "${url}/api/embed" 2>/dev/null`"
   qvec="`printf '%s' "${response}" | jq -c '.embeddings[0] // empty' 2>/dev/null`"

   if [ -z "${qvec}" ]
   then
      exekutor rm -f "${candfile}" "${docmap}" "${pairs}" "${dotfile}" \
         "${bmrank}" "${cosrank}" "${fused}" "${docfinal}"
      fail "No query vector from \"${url}\". Fix the embedding service or use \"--textual\"."
   fi

   local ids
   local vecjson

   ids="`cut -f1 "${candfile}" | paste -sd, -`"
   vecjson="`sqlite3 -json "${dbpath}" \
      "SELECT chunk_id, vec FROM chunk_vectors
        WHERE model = '${esc_model}' AND chunk_id IN (${ids});"`"
   if [ -z "${vecjson}" ]
   then
      vecjson="[]"
   fi

   printf '%s' "${vecjson}" | jq -r '.[] | "\(.chunk_id)\t\(.vec)"' > "${pairs}"

   awk -F'\t' -v qv="${qvec}" '
      function dot( a, b,   n, i, s, aa, bb)
      {
         gsub(/\[/, "", a); gsub(/\]/, "", a);
         gsub(/\[/, "", b); gsub(/\]/, "", b);
         n = split(a, aa, ",");
         split(b, bb, ",");
         s = 0;
         for (i = 1; i <= n; i++)
         {
            s += aa[i] * bb[i];
         }
         return s;
      }
      {
         print $1 "\t" dot(qv, $2);
      }' "${pairs}" > "${dotfile}"

   awk -F'\t' '{ print $1 "\t" NR }' "${candfile}" > "${bmrank}"
   LC_ALL=C sort -t$'\t' -k2,2gr "${dotfile}" \
      | awk -F'\t' '{ print $1 "\t" NR }' > "${cosrank}"

   awk -F'\t' -v k="${MULLE__SEARCH_RRF_K}" -v n="${n}" '
      FNR == NR { br[$1] = $2; next }
      { cr[$1] = $2 }
      END {
         for (id in br)
         {
            c = (id in cr) ? cr[id] : n + 1;
            printf "%s\t%.9f\n", id, 1 / (k + br[id]) + 1 / (k + c);
         }
      }' "${bmrank}" "${cosrank}" \
      | LC_ALL=C sort -t$'\t' -k2,2gr > "${fused}"

   awk -F'\t' '
      FNR == NR { doc[$1] = $2; total[$1] = $3; next }
      {
         d = doc[$1];
         score[d] += $2;
         if (!(d in best) || $2 + 0 > best_score[d] + 0 \
             || ($2 + 0 == best_score[d] + 0 && $1 + 0 < best[d] + 0))
         {
            best[d] = $1;
            best_score[d] = $2;
         }
      }
      END {
         for (d in score)
         {
            printf "%s\t%s\t%.9f\n", d, best[d], \
               (total[d] > 0 ? score[d] / total[d] : score[d]);
         }
      }' "${docmap}" "${fused}" \
      | LC_ALL=C sort -t$'\t' -k3,3gr \
      | head -n "${limit}" > "${docfinal}"

   if [ -s "${docfinal}" ]
   then
      search::query::print_docs "${dbpath}" "${escq}" "${docfinal}" "${mode}" "${grouped}" \
         "${scoped}" "${scope_sql}" "${explain}" "${explain_terms}"
   else
      search::query::run_bm25 "${dbpath}" "${escq}" "${limit}" "${mode}" "${grouped}" \
         "${scoped}" "${scope_sql}" "${scope_predicate}" "${required_predicate}" \
         "${explain}" "${explain_terms}"
   fi

   exekutor rm -f "${candfile}" "${docmap}" "${pairs}" "${dotfile}" \
      "${bmrank}" "${cosrank}" "${fused}" "${docfinal}"
}


#
# BM25 candidates and independent vec0 KNN candidates, fused by reciprocal
# rank fusion. This is what lets a semantically related document enter the
# result set even when it lacks the literal query terms. Chunk scores are
# summed per document and normalized by the document's total chunk count.
#
search::query::run_hybrid()
{
   log_entry "search::query::run_hybrid" "$@"

   local dbpath="$1"
   local query="$2"
   local escq="$3"
   local limit="$4"
   local n="$5"
   local vector_n="$6"
   local model="$7"
   local url="$8"
   local mode="$9"
   local grouped="${10}"
   local scoped="${11}"
   local scope_sql="${12}"
   local scope_predicate="${13}"
   local required_predicate="${14}"
   local explain="${15}"
   local explain_terms="${16}"

   local bmfile
   local bmrank
   local docfinal
   local docmap
   local esc_model
   local esc_qvec
   local fused
   local ids
   local payload
   local qvec
   local response
   local vecfile
   local vecmap
   local vecrankmap

   r_make_tmp; bmfile="${RVAL}"
   r_make_tmp; bmrank="${RVAL}"
   r_make_tmp; docfinal="${RVAL}"
   r_make_tmp; docmap="${RVAL}"
   r_make_tmp; fused="${RVAL}"
   r_make_tmp; vecfile="${RVAL}"
   r_make_tmp; vecmap="${RVAL}"
   r_make_tmp; vecrankmap="${RVAL}"

   esc_model="`printf '%s' "${model}" | sed "s/'/''/g"`"

   sqlite3 -separator $'\t' "${dbpath}" \
      "${scope_sql}
       SELECT c.id, c.doc_id, bm25(docs_fts, 10.0, 1.0) AS rank,
              (SELECT count(*) FROM chunks ct WHERE ct.doc_id = c.doc_id) AS total_chunks
         FROM docs_fts JOIN chunks c ON c.id = docs_fts.rowid
        WHERE docs_fts MATCH '${escq}'
          ${required_predicate}
          ${scope_predicate}
        ORDER BY rank LIMIT ${n};" > "${bmfile}" || true

   payload="`jq -nc --arg m "${model}" --arg q "${query}" '{model: $m, input: [$q]}'`"
   response="`printf '%s' "${payload}" | curl -sS --max-time 60 \
                  -H 'Content-Type: application/json' \
                  --data-binary @- "${url}/api/embed" 2>/dev/null`"
   qvec="`printf '%s' "${response}" | jq -c '.embeddings[0] // empty' 2>/dev/null`"

   if [ -z "${qvec}" ]
   then
      exekutor rm -f "${bmfile}" "${bmrank}" "${docfinal}" "${docmap}" \
         "${fused}" "${vecfile}" "${vecmap}" "${vecrankmap}"
      fail "No query vector from \"${url}\". Fix the embedding service or use \"--textual\"."
   fi

   esc_qvec="`printf '%s' "${qvec}" | sed "s/'/''/g"`"

   search::vec::sqlite3 -separator $'\t' "${dbpath}" \
      "SELECT chunk_id, distance
         FROM chunk_vec
        WHERE embedding MATCH '${esc_qvec}'
          AND k = ${vector_n}
          AND model = '${esc_model}'
        ORDER BY distance;" > "${vecfile}" 2>/dev/null || true

   if [ ! -s "${vecfile}" ]
   then
      exekutor rm -f "${bmfile}" "${bmrank}" "${docfinal}" "${docmap}" \
         "${fused}" "${vecfile}" "${vecmap}" "${vecrankmap}"
      fail "No vector candidates for \"${model}\". Run \"${MULLE_USAGE_NAME} index\" or use \"--textual\"."
   fi

   #
   # Map vector chunk ids to documents and apply the same scope as BM25.
   # Vector ranks are assigned after filtering, so out-of-scope chunks do not
   # leave holes in the ranking.
   #
   : > "${vecmap}"
   ids="`cut -f1 "${vecfile}" | paste -sd, -`"
   if [ -n "${ids}" ]
   then
      sqlite3 -separator $'\t' "${dbpath}" \
         "${scope_sql}
          SELECT c.id, c.doc_id,
                 (SELECT count(*) FROM chunks ct WHERE ct.doc_id = c.doc_id)
            FROM chunks c
            JOIN chunk_vectors cv
              ON cv.chunk_id = c.id AND cv.model = '${esc_model}'
           WHERE c.id IN (${ids})
             ${required_predicate}
             ${scope_predicate};" > "${vecmap}" 2>/dev/null || true
   fi

   : > "${vecrankmap}"
   if [ -s "${vecmap}" ]
   then
      awk -F'\t' '
         FNR == NR { doc[$1] = $2; total[$1] = $3; next }
         ($1 in doc) { print $1 "\t" ++rank "\t" doc[$1] "\t" total[$1] }
      ' "${vecmap}" "${vecfile}" > "${vecrankmap}"
   fi

   if [ ! -s "${vecrankmap}" ]
   then
      if [ -z "${required_predicate}" ]
      then
         exekutor rm -f "${bmfile}" "${bmrank}" "${docfinal}" "${docmap}" \
            "${fused}" "${vecfile}" "${vecmap}" "${vecrankmap}"
         fail "No in-scope vector candidates. Run \"${MULLE_USAGE_NAME} index\" or use \"--textual\"."
      fi
      exekutor rm -f "${bmfile}" "${bmrank}" "${docfinal}" "${docmap}" \
         "${fused}" "${vecfile}" "${vecmap}" "${vecrankmap}"
      search::query::run_bm25 "${dbpath}" "${escq}" "${limit}" "${mode}" "${grouped}" \
         "${scoped}" "${scope_sql}" "${scope_predicate}" "${required_predicate}" \
         "${explain}" "${explain_terms}"
      return 0
   fi

   awk -F'\t' '{ print $1 "\t" NR }' "${bmfile}" > "${bmrank}"

   awk -F'\t' '{ print $1 "\t" $2 "\t" $4 }' "${bmfile}" > "${docmap}"
   awk -F'\t' '{ print $1 "\t" $3 "\t" $4 }' "${vecrankmap}" >> "${docmap}"

   awk -F'\t' -v k="${MULLE__SEARCH_RRF_K}" \
      -v bmfile="${bmrank}" -v vecfile="${vecrankmap}" '
      FILENAME == bmfile { br[$1] = $2; next }
      FILENAME == vecfile { vr[$1] = $2; next }
      END {
         for (id in br)
         {
            score = 1 / (k + br[id]);
            if (id in vr)
            {
               score += 1 / (k + vr[id]);
            }
            printf "%s\t%.9f\t1\n", id, score;
         }
         for (id in vr)
         {
            if (!(id in br))
            {
               printf "%s\t%.9f\t0\n", id, 1 / (k + vr[id]);
            }
         }
      }' "${bmrank}" "${vecrankmap}" > "${fused}"

   awk -F'\t' '
      FNR == NR { doc[$1] = $2; total[$1] = $3; next }
      {
         d = doc[$1];
         if (d == "")
         {
            next;
         }
         score[d] += $2;
         if (!(d in best) || $2 + 0 > best_score[d] + 0 \
             || ($2 + 0 == best_score[d] + 0 && $1 + 0 < best[d] + 0))
         {
            best[d] = $1;
            best_score[d] = $2;
            lexical[d] = $3;
         }
      }
      END {
         for (d in score)
         {
            printf "%s\t%s\t%.9f\t%s\n", d, best[d], \
               (total[d] > 0 ? score[d] / total[d] : score[d]), lexical[d];
         }
      }' "${docmap}" "${fused}" \
      | LC_ALL=C sort -t$'\t' -k3,3gr \
      | head -n "${limit}" > "${docfinal}"

   if [ -s "${docfinal}" ]
   then
      search::query::print_docs "${dbpath}" "${escq}" "${docfinal}" "${mode}" "${grouped}" \
         "${scoped}" "${scope_sql}" "${explain}" "${explain_terms}"
   else
      search::query::run_bm25 "${dbpath}" "${escq}" "${limit}" "${mode}" "${grouped}" \
         "${scoped}" "${scope_sql}" "${scope_predicate}" "${required_predicate}" \
         "${explain}" "${explain_terms}"
   fi

   exekutor rm -f "${bmfile}" "${bmrank}" "${docfinal}" "${docmap}" \
      "${fused}" "${vecfile}" "${vecmap}" "${vecrankmap}"
}


search::query::do()
{
   log_entry "search::query::do" "$@"

   local dbpath
   local limit="10"
   local n="50"
   local vector_n="${MULLE__SEARCH_VECTOR_N}"
   local model="${MULLE__SEARCH_EMBED_MODEL}"
   local model_given="NO"
   local stored_model
   local url="${MULLE__SEARCH_EMBED_URL}"
   local json="NO"
   local grouped="YES"
   local rerank="YES"
   local kinds=""
   local repos
   local all="NO"
   local explain="NO"
   local explain_terms=""
   local scoped
   local scope_sql
   local scope_predicate
   local repo
   local esc_repo

   repos=""

   while [ "$#" -ne 0 ]
   do
      case "$1" in
         --db)
            [ "$#" -eq 1 ] && search::query::usage "Missing argument to \"$1\""
            shift
            dbpath="$1"
         ;;

         --limit)
            [ "$#" -eq 1 ] && search::query::usage "Missing argument to \"$1\""
            shift
            limit="$1"
         ;;

         --n)
            [ "$#" -eq 1 ] && search::query::usage "Missing argument to \"$1\""
            shift
            n="$1"
         ;;

         --vector-n)
            [ "$#" -eq 1 ] && search::query::usage "Missing argument to \"$1\""
            shift
            vector_n="$1"
         ;;

         --model)
            [ "$#" -eq 1 ] && search::query::usage "Missing argument to \"$1\""
            shift
            model="$1"
            model_given="YES"
         ;;

         --url)
            [ "$#" -eq 1 ] && search::query::usage "Missing argument to \"$1\""
            shift
            url="$1"
         ;;

         --textual|--no-rerank)
            rerank="NO"
         ;;

         --kind)
            [ "$#" -eq 1 ] && search::query::usage "Missing argument to \"$1\""
            shift
            r_add_line "${kinds}" "$1"
            kinds="${RVAL}"
         ;;

         --howto)
            r_add_line "${kinds}" "howto"
            kinds="${RVAL}"
         ;;

         --api)
            r_add_line "${kinds}" "api"
            kinds="${RVAL}"
         ;;

         --docs)
            r_add_line "${kinds}" "docs"
            kinds="${RVAL}"
         ;;

         --repo)
            [ "$#" -eq 1 ] && search::query::usage "Missing argument to \"$1\""
            shift
            r_add_line "${repos}" "$1"
            repos="${RVAL}"
         ;;

         --all)
            all="YES"
         ;;

         --json)
            json="YES"
         ;;

         --explain)
            explain="YES"
         ;;

         --plain)
            grouped="NO"
         ;;

         --)
            shift
            break
         ;;

         -*)
            search::query::usage "Unknown option \"$1\""
         ;;

         *)
            break
         ;;
      esac

      shift
   done

   if [ "$#" -eq 0 ]
   then
      search::query::usage "Missing query"
   fi

   local kind
   local kind_list
   local normalized_kinds=""

   for kind in ${kinds}
   do
      case "${kind}" in
         howto|api)
         ;;

         docs)
            kind="dox"
         ;;

         *)
            search::query::usage "Unknown kind \"${kind}\""
         ;;
      esac

      r_add_line "${normalized_kinds}" "${kind}"
      normalized_kinds="${RVAL}"
   done

   if [ -z "${dbpath}" ]
   then
      search::default_db_path
      dbpath="${RVAL}"
   fi

   if [ ! -f "${dbpath}" ]
   then
      fail "No search database at \"${dbpath}\". Run \"${MULLE_USAGE_NAME} add\" or \"mulle-sde search update\" first."
   fi

   if ! command -v sqlite3 >/dev/null 2>&1
   then
      fail "sqlite3 not found in PATH"
   fi

   #
   # Without an explicit --model, rerank with the model that built the
   # vectors (recorded by `embed`).
   #
   if [ "${model_given}" = "NO" ]
   then
      stored_model="`sqlite3 "${dbpath}" "SELECT value FROM meta WHERE key = 'embed_model';" 2>/dev/null`"
      if [ -n "${stored_model}" ]
      then
         model="${stored_model}"
      fi
   fi

   local query="$*"
   local ftsquery
   local parsed_kinds
   local prepared
   local required_predicate
   local rest

   local mode="list"
   if [ "${json}" = "YES" ]
   then
      mode="json"
   fi

   #
   # The raw query is embedded (natural language). The parsed query is for
   # FTS5: bare terms are OR-ed, "+term" is required, "-term" is excluded.
   #
   prepared="`search::query::parse "${query}"`"
   ftsquery="${prepared%%$'\t'*}"
   rest="${prepared#*$'\t'}"
   required_predicate="${rest%%$'\t'*}"
   parsed_kinds="${rest#*$'\t'}"

   for kind in `printf '%s' "${parsed_kinds}" | tr ',' ' '`
   do
      case "${kind}" in
         howto|api)
         ;;

         docs)
            kind="dox"
         ;;

         *)
            search::query::usage "Unknown kind \"${kind}\""
         ;;
      esac

      r_add_line "${normalized_kinds}" "${kind}"
      normalized_kinds="${RVAL}"
   done

   local escaped_query

   escaped_query="`printf '%s' "${ftsquery}" | sed "s/'/''/g"`"

   if [ "${explain}" = "YES" ]
   then
      explain_terms="`search::query::r_explain_terms "${query}"`"
   fi

   #
   # The scope is entirely caller-supplied. An empty _scope means "all
   # sources"; a populated one means "global sources plus these repos".
   #
   scoped="NO"
   scope_sql="CREATE TEMP TABLE _scope (repo TEXT PRIMARY KEY);"

   if [ "${all}" != "YES" ] && [ -n "${repos}" ]
   then
      scoped="YES"
      while IFS= read -r repo
      do
         [ -z "${repo}" ] && continue
         esc_repo="`printf '%s' "${repo}" | sed "s/'/''/g"`"
         scope_sql="${scope_sql} INSERT OR IGNORE INTO _scope (repo) VALUES ('${esc_repo}');"
      done <<< "${repos}"
   fi

   scope_predicate=""
   if [ "${scoped}" = "YES" ]
   then
      scope_predicate="AND EXISTS (SELECT 1 FROM locations l
                   JOIN sources s ON s.id = l.source_id
                  WHERE l.doc_id = c.doc_id
                    AND (s.visibility = 'global'
                         OR s.repo IN (SELECT repo FROM _scope)))"
   fi

   #
   # --repo needs the v5 source visibility columns. Do not write from the
   # read path; require an explicit rebuild through `add`.
   #
   if [ "${scoped}" = "YES" ]
   then
      local has_visibility
      local existing_version

      has_visibility="`sqlite3 "${dbpath}" \
         "SELECT count(*) FROM pragma_table_info('sources') WHERE name = 'visibility';" 2>/dev/null`"
      if [ "${has_visibility}" != "1" ]
      then
         existing_version="`sqlite3 "${dbpath}" \
            "SELECT value FROM meta WHERE key = 'schema_version';" 2>/dev/null`"
         fail "Database \"${dbpath}\" has schema ${existing_version:-unknown}, which does not support --repo. Run \"${MULLE_USAGE_NAME} add --rebuild\"."
      fi
   fi

   if [ -n "${normalized_kinds}" ]
   then
      kind_list=""
      for kind in ${normalized_kinds}
      do
         kind_list="${kind_list}${kind_list:+,}'${kind}'"
      done
      scope_predicate="${scope_predicate}
             AND c.doc_id IN (SELECT id FROM docs WHERE kind IN (${kind_list}))"
   fi

   #
   # A vector database must not silently become textual search. If vectors
   # exist for this model, either use them or make the user ask for
   # --textual explicitly.
   #
   local chunk_count
   local esc_model
   local has_table
   local use_hybrid="NO"
   local use_rerank="NO"
   local vcount

   if [ "${rerank}" = "YES" ]
   then
      esc_model="`printf '%s' "${model}" | sed "s/'/''/g"`"
      has_table="`sqlite3 "${dbpath}" \
         "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'chunk_vectors';" 2>/dev/null`"
      if [ "${has_table}" = "1" ]
      then
         vcount="`sqlite3 "${dbpath}" \
            "SELECT count(*) FROM chunk_vectors WHERE model = '${esc_model}';" 2>/dev/null`"
         if [ -n "${vcount}" ] && [ "${vcount}" -gt 0 ]
         then
            chunk_count="`sqlite3 "${dbpath}" \
               "SELECT count(*) FROM chunks;" 2>/dev/null`"
            if [ -n "${chunk_count}" ] && [ "${vcount}" -lt "${chunk_count}" ]
            then
               fail "Vector index incomplete (${vcount}/${chunk_count} chunks embedded). Run \"${MULLE_USAGE_NAME} index\" or use \"--textual\"."
            fi

            if ! command -v curl >/dev/null 2>&1 \
               || ! command -v jq >/dev/null 2>&1
            then
               fail "Vector search requires curl and jq. Install them or use \"--textual\"."
            fi

            if search::vec::has_index "${dbpath}" "${model}"
            then
               use_hybrid="YES"
            else
               use_rerank="YES"
               if search::vec::r_extension
               then
                  log_warning "Vector index missing; run \"${MULLE_USAGE_NAME} index\" for full vector search (semantic rerank only)"
               else
                  log_warning "sqlite-vec unavailable; full vector search is impaired (semantic rerank only)"
               fi
            fi
         fi
      fi
   fi

   if [ "${use_hybrid}" = "YES" ]
   then
      search::query::run_hybrid "${dbpath}" "${query}" "${escaped_query}" \
         "${limit}" "${n}" "${vector_n}" "${model}" "${url}" "${mode}" "${grouped}" \
         "${scoped}" "${scope_sql}" "${scope_predicate}" "${required_predicate}" \
         "${explain}" "${explain_terms}"
   elif [ "${use_rerank}" = "YES" ]
   then
      search::query::run_rerank "${dbpath}" "${query}" "${escaped_query}" \
         "${limit}" "${n}" "${model}" "${url}" "${mode}" "${grouped}" \
         "${scoped}" "${scope_sql}" "${scope_predicate}" "${required_predicate}" \
         "${explain}" "${explain_terms}"
   else
      search::query::run_bm25 "${dbpath}" "${escaped_query}" "${limit}" "${mode}" "${grouped}" \
         "${scoped}" "${scope_sql}" "${scope_predicate}" "${required_predicate}" \
         "${explain}" "${explain_terms}"
   fi
}


###
###  MAIN
###
search::query::main()
{
   log_entry "search::query::main" "$@"

   search::query::do "$@"
}
