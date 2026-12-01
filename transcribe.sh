#!/bin/bash
# transcribe.sh <audio.wav> <lang>
# Prints transcribed text to stdout.
# - Swedish (sv): uses pianissimo-server (KlangAI/pianissimo-sv-mlx on 127.0.0.1:8179),
#   ~0.25s on Apple Silicon with custom vocabulary boosting and no VAD dropouts.
#   Falls back automatically to whisper-server (8178), then whisper-cli.
# - English (en) and others: uses whisper-server (ggml-large-v3-turbo on 127.0.0.1:8178),
#   retrying once without VAD via whisper-cli if VAD drops quiet speech.
set -e
export PATH="/opt/homebrew/bin:$PATH"

AUDIO="$1"
DICT_LANG="$2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODEL="$SCRIPT_DIR/models/ggml-large-v3-turbo.bin"
PIANISSIMO_URL="http://127.0.0.1:8179/inference"
WHISPER_URL="http://127.0.0.1:8178/inference"
VOCAB_FILE="$SCRIPT_DIR/vocabulary.txt"
FIX_FILE="$SCRIPT_DIR/replacements.txt"

if [ ! -f "$AUDIO" ]; then
  echo "Audio file not found: $AUDIO" >&2
  exit 2
fi

# Vocabulary as initial prompt for Whisper: "Portfoliobox, CareRouter, ..."
PROMPT=""
if [ -f "$VOCAB_FILE" ]; then
  PROMPT=$(grep -v -e '^#' -e '^[[:space:]]*$' "$VOCAB_FILE" | paste -sd ',' - | sed 's/,/, /g')
  [ -n "$PROMPT" ] && PROMPT="$PROMPT."
fi

# Word replacements from replacements.txt ("mörgat => mergat")
fix() {
  if [ -f "$FIX_FILE" ]; then
    perl -CSD -Mutf8 -e 'open my $f, "<:utf8", shift or exit; my @r; while (<$f>) { next if /^#/ || !/=>/; chomp; my ($a, $b) = split /\s*=>\s*/, $_, 2; $a =~ s/^\s+//; $b =~ s/\s+$//; push @r, [$a, $b]; } while (my $l = <STDIN>) { for (@r) { my ($a, $b) = @$_; $l =~ s{(?<!\w)(\Q$a\E)(?!\w)}{my $m = $1; $m !~ /\p{Ll}/ ? uc($b) : $m =~ /^\p{Lu}/ ? ucfirst($b) : $b}gie; } print $l; }' "$FIX_FILE"
  else
    cat
  fi
}

clean() {
  tr '\n\t' '  ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//' | fix
}

# 1. Swedish primary: Klang Pianissimo MLX server (fast, accurate, no VAD drops)
if [ "$DICT_LANG" = "sv" ]; then
  if TEXT=$(curl -sf --max-time 180 "$PIANISSIMO_URL" \
      --data-urlencode "path=$AUDIO"); then
    printf '%s' "$TEXT" | clean
    exit 0
  fi
  echo "pianissimo-server not reachable, falling back to whisper-server" >&2
fi

# 2. Whisper server (primary for English; fallback for Swedish)
if TEXT=$(curl -sf --max-time 180 "$WHISPER_URL" \
    -F file=@"$AUDIO" \
    -F language="$DICT_LANG" \
    -F response_format=text \
    -F temperature=0.0 \
    -F prompt="$PROMPT"); then
  CLEANED=$(printf '%s' "$TEXT" | clean)
  if [ -n "$CLEANED" ]; then
    printf '%s' "$CLEANED"
    exit 0
  fi
  # If VAD returned empty on a file larger than ~0.5s of audio, retry once without VAD
  FSIZE=$(stat -f%z "$AUDIO" 2>/dev/null || echo 0)
  if [ "$FSIZE" -le 16044 ]; then
    exit 0
  fi
  echo "whisper-server returned empty on ${FSIZE}B audio, retrying without VAD via whisper-cli" >&2
else
  echo "whisper-server not reachable, falling back to whisper-cli" >&2
fi

if [ ! -f "$MODEL" ]; then
  echo "Model not found: $MODEL. Run install.sh first." >&2
  exit 3
fi

OUT_PREFIX="/tmp/whisper-output-$$"
whisper-cli \
  -m "$MODEL" \
  -l "$DICT_LANG" \
  -f "$AUDIO" \
  --prompt "$PROMPT" \
  -nt \
  -otxt \
  -of "$OUT_PREFIX" >/dev/null 2>&1

if [ -f "${OUT_PREFIX}.txt" ]; then
  clean < "${OUT_PREFIX}.txt"
  rm -f "${OUT_PREFIX}.txt"
else
  echo "whisper-cli produced no output" >&2
  exit 4
fi
