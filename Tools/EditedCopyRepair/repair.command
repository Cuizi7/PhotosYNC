#!/bin/zsh -f
set -euo pipefail
umask 077
print -u2 '此工具仅适用于旧数据库，请使用独立检出的 v0.5.5 及该版本自带的 repair.command。'
exit 64
