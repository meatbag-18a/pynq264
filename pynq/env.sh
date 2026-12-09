# Source this after pynq/install.sh:  source pynq/env.sh
_pynq_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$_pynq_dir/opt/export.sh" ]]; then
	# shellcheck source=/dev/null
	source "$_pynq_dir/opt/export.sh"
	# yosys -m ghdl finds the plugin in its own share/yosys/plugins directory.
	export PYNQ_TOOLS="$_pynq_dir/opt"
	export UBOOT_SRC="$_pynq_dir/src/u-boot"
else
	echo "pynq/opt not built yet: run pynq/install.sh" >&2
fi
unset _pynq_dir
