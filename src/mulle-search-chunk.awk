#
# Chunk a markdown document into paragraph/sentence-bounded pieces of
# MIN..MAX characters, carrying an OVERLAP tail into the next chunk.
#
# Input : markdown file (one path argument)
# Output: chunks separated by the ASCII record separator (0x1E)
#
# Parameters (via -v): min, max, ovl  (characters)
#
# Boundaries, in priority order:
#   1. blank-line separated paragraphs
#   2. sentence endings ([.!?] followed by space/newline/end)
#   3. hard cut at max
#

BEGIN {
   RS = ""
   SEP = sprintf( "%c", 30 )
}

{
   p = $0
   gsub( /^[ \t\n]+/, "", p )
   gsub( /[ \t\n]+$/, "", p )
   if ( length( p ) )
   {
      np++
      P[np] = p
   }
}

function trim( s )
{
   sub( /^[ \t\n]+/, "", s )
   sub( /[ \t\n]+$/, "", s )
   return s
}

# Append one sentence/hard-cut piece to the global W[] work list.
function push_piece( piece )
{
   piece = trim( piece )
   if ( piece == "" )
      return
   wn++
   W[wn] = piece
}

# Break an over-long string into <= max pieces, preferring sentence ends.
function split_pieces( s,   i, len, c, buf )
{
   len = length( s )
   buf = ""

   for ( i = 1; i <= len; i++ )
   {
      c = substr( s, i, 1 )
      buf = buf c

      if ( (c == "." || c == "!" || c == "?") \
           && (i == len || substr( s, i + 1, 1 ) == " " || substr( s, i + 1, 1 ) == "\n") )
      {
         while ( length( buf ) > max )
         {
            push_piece( substr( buf, 1, max ) )
            buf = substr( buf, max + 1 )
         }
         push_piece( buf )
         buf = ""
      }
      else if ( length( buf ) >= max )
      {
         push_piece( buf )
         buf = ""
      }
   }
   push_piece( buf )
}

# Trailing context of a chunk, snapped forward off a partial word.
function tail_overlap( s,   t, idx )
{
   if ( ovl <= 0 || length( s ) <= ovl )
      return s

   t = substr( s, length( s ) - ovl + 1 )

   idx = index( t, " " )
   if ( idx > 0 )
      t = substr( t, idx + 1 )

   return trim( t )
}

END {
   # 1. Flatten: replace over-long paragraphs with their pieces.
   wn = 0
   for ( i = 1; i <= np; i++ )
   {
      if ( length( P[i] ) > max )
         split_pieces( P[i] )
      else
         push_piece( P[i] )
   }

   # 2. Greedily pack pieces into chunks, leaving room for overlap.
   ci = 0
   cur = ""

   for ( i = 1; i <= wn; i++ )
   {
      cap = ( ci == 0 ) ? max : ( max - ovl )

      if ( cur == "" )
         cur = W[i]
      else if ( length( cur ) + 2 + length( W[i] ) <= cap )
         cur = cur "\n\n" W[i]
      else
      {
         ci++
         C[ci] = cur
         cur = W[i]
      }
   }

   if ( cur != "" )
   {
      ci++
      C[ci] = cur
   }

   # 3. Enforce a minimum: fold a trailing crumb into its predecessor.
   if ( ci >= 2 && length( C[ci] ) < min )
   {
      if ( length( C[ci - 1] ) + 2 + length( C[ci] ) <= max )
      {
         C[ci - 1] = C[ci - 1] "\n\n" C[ci]
         delete C[ci]
         ci--
      }
   }

   # 4. Emit, prefixing each chunk after the first with the overlap tail.
   for ( i = 1; i <= ci; i++ )
   {
      out = C[i]
      if ( i > 1 && ovl > 0 )
      {
         t = tail_overlap( C[i - 1] )
         if ( t != "" )
            out = t "\n\n" out
      }
      printf "%s%s", out, SEP
   }
}
