# Ensure XDG_RUNTIME_DIR is set on non-graphical SSH login shells (e.g. side2d fleet)
if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$(id -u)" ]; then
  export XDG_RUNTIME_DIR="/run/user/$(id -u)"
fi
