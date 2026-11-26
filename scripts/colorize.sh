#!/bin/bash
#
# colorize.sh  (stdin -> stdout)
#
# Colours whole lines so problems stand out: errors red, warnings yellow, "ok" lines green.
# Matches this project's own messages ("Error:", "WARNING:", "FAIL:", "WARN:", "ok:"), the installer's
# logrus levels (level=error / level=warning), kubectl's "Error from server" and the ❌ ⚠ ✅ markers.
# Lines are flushed immediately (live output). KKP_COLOR=never or NO_COLOR passes everything through.
# Ctrl-C is ignored here so the rest of a dying command's output is still shown.
trap '' INT

if [ -n "${NO_COLOR:-}" ] || [ "${KKP_COLOR:-auto}" = never ]; then
  exec cat
fi

exec awk '
BEGIN { esc = sprintf("%c", 27); red = esc "[1;31m"; yel = esc "[1;33m"; grn = esc "[32m"; off = esc "[0m" }
{
  if ($0 ~ /(^|[^A-Za-z])(Error:|ERROR:|FAIL:)|Error from server|level=error|❌/) c = red
  else if ($0 ~ /(^|[^A-Za-z])(WARNING:|WARN:)|level=warn|⚠/) c = yel
  else if ($0 ~ /^ok: |✅/) c = grn
  else c = ""
  if (c != "") print c $0 off; else print $0
  fflush()
}'
