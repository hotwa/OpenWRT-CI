# opencode runtime: disable automatic LSP downloads in shells without
# overriding global XDG_* directories.  OpenCode-specific XDG paths are
# applied exclusively inside /usr/bin/opencode so other XDG tools are not
# redirected into /data/opencode/.
export OPENCODE_DISABLE_LSP_DOWNLOAD=1
