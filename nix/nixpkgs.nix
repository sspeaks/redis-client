# nixpkgs pinned to the revision in flake.lock (nixos-25.05), so that
# `nix-shell` and `nix-build` resolve the same Haskell package set whatever
# NIX_PATH says. hask-redis-mux requires time <1.13, which newer nixpkgs
# (GHC 9.12, time 1.14) cannot satisfy. Keep in step with flake.lock.
import (builtins.fetchTarball {
  url = "https://github.com/NixOS/nixpkgs/archive/36ab78dab7da2e4e27911007033713bab534187b.tar.gz";
  sha256 = "sha256-urV51uWH7fVnhIvsZIELIYalMYsyr2FCalvlRTzqWRw=";
})
