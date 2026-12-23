#!/bin/bash
# LHa for UNIX をビルドして ~/.local/bin/lha-unix に置く（install）。job の最後にその link を消す（remove-link）。
# Lhasa は展開専用。逆方向の -o6 / -o7 試験には別の実行ファイルを置く。
# source は runner の一時領域でビルドするだけで、製品・fixture へ取り込まない。
set -euo pipefail

commit=16619b066b189ef289bb8b07b37d1c38d550da99
checkout="$RUNNER_TEMP/lha-unix-source"
if [ "$RUNNER_ENVIRONMENT" = self-hosted ]; then
  # 自前の runner は job をまたいで残るので、commit ごとに一度だけビルドして使い回す。
  # 同じ host の runner 同士では共有しない（使用中の実行ファイルを他の job が作り直さないようにする）。
  prefix="$RUNNER_TOOL_CACHE/lha-unix/$RUNNER_NAME/$commit"
else
  prefix="$RUNNER_TEMP/lha-unix-install"
fi
# make install まで終わった印。途中で止まったビルドは使わない。
marker="$prefix/.complete"
link="$HOME/.local/bin/lha-unix"

case "${1:-}" in
  install)
    # 起動も確かめ、host の更新で動かなくなった実行ファイルは作り直す。
    if [ -f "$marker" ] && "$prefix/bin/lha" --help >/dev/null 2>&1; then
      echo "Reusing LHa for UNIX: $prefix"
    else
      rm -rf "$checkout" "$prefix"
      git clone https://github.com/jca02266/lha.git "$checkout"
      git -C "$checkout" checkout "$commit"
      cd "$checkout"
      autoreconf -fi
      ./configure --prefix="$prefix"
      make -j2
      make install
      touch "$marker"
    fi
    mkdir -p "$HOME/.local/bin"
    ln -sfn "$prefix/bin/lha" "$link"
    ;;
  remove-link)
    if [ -L "$link" ] && [ "$(readlink "$link")" = "$prefix/bin/lha" ]; then
      rm "$link"
    fi
    ;;
  *)
    echo "usage: lha-unix.sh install|remove-link" >&2
    exit 2
    ;;
esac
