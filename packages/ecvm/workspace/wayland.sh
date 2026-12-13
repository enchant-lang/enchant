# Shared by ecinit and the app launcher in the guest.
set -eu
export LANG=C.UTF-8 SHELL=/bin/sh GDK_BACKEND=wayland GDK_DPI_SCALE=1.2
export FONTCONFIG_FILE=/tmp/fonts.conf WAYLAND_DISPLAY=wayland-0
case "$1" in
  compositor)
    mkdir -p "$HOME/.config/labwc"
    for fonts in /nix/store/*-dejavu-fonts-[0-9]*/share/fonts; do
      echo "<fontconfig><dir>$fonts</dir><cachedir>/tmp/fc</cachedir></fontconfig>" >"$FONTCONFIG_FILE"
    done
    cat >"$HOME/.config/labwc/rc.xml" <<'XML'
<labwc_config>
  <keyboard><default /></keyboard>
  <mouse><default /></mouse>
  <windowRules>
    <windowRule identifier="foot"><action name="MoveTo" x="48" y="125"/></windowRule>
    <windowRule identifier="galculator"><action name="MoveTo" x="800" y="110"/></windowRule>
  </windowRules>
</labwc_config>
XML
    if test -f /tmp/ecvm-single; then
        printf '%s\n' '<labwc_config><windowRules><windowRule identifier="*"><action name="ToggleFullscreen"/></windowRule></windowRules></labwc_config>' >"$HOME/.config/labwc/rc.xml"
    fi
    unset WAYLAND_DISPLAY
    export WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_HEADLESS_OUTPUTS=1
    exec labwc ;;
  stream)
    until [ -S /run/wayland-0 ]; do sleep .05; done
    ln -sf wayland-0 /run/wayland-1
    swaybg -c '#344b68' &
    if ! test -f /tmp/ecvm-single; then sh .ecvm/wayland.sh app foot & fi
    exec wayvnc -w -R 127.0.0.1 6080 ;;
  app)
    shift
    if [ "$1" = foot ]; then
      exec foot -f 'DejaVu Sans Mono:size=15' -w 690x450 -o pad=16x16 /bin/sh
    fi
    exec "$@" ;;
esac
