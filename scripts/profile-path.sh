#!/bin/sh

# harness-docker runs login shells on Alpine, whose /etc/profile resets PATH
# and would otherwise drop tool locations added by image ENV PATH directives.
case ":$PATH:" in
  *:/usr/local/go/bin:*) ;;
  *) PATH="/usr/local/go/bin:$PATH" ;;
esac

case ":$PATH:" in
  *:/usr/local/cargo/bin:*) ;;
  *) PATH="/usr/local/cargo/bin:$PATH" ;;
esac

case ":$PATH:" in
  *:/usr/local/custom-bin:*) ;;
  *) PATH="/usr/local/custom-bin:$PATH" ;;
esac

case ":$PATH:" in
  *:"$HOME"/.local/bin:*) ;;
  *) PATH="$HOME/.local/bin:$PATH" ;;
esac

# A CARGO_HOME other than the image's own holds cargo install --root binaries.
if [ -n "${CARGO_HOME:-}" ] && [ "$CARGO_HOME" != /usr/local/cargo ]; then
  case ":$PATH:" in
    *:"$CARGO_HOME"/bin:*) ;;
    *) PATH="$PATH:$CARGO_HOME/bin" ;;
  esac
fi

export PATH
