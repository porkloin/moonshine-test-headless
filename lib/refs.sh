# Which code to test.

# Keyed by SIDE/PROJECT, where SIDE is test or base.
declare -A owner repo kind value label commit dir
# Declared here because the summary can need them before they're set.
declare -A code_ref code_id
projects=()

# parse_ref SIDE PROJECT=REF: fill in the arrays for PROJECT's REF.
parse_ref() {
	local side=$1 p=${2%%=*} r=${2#*=} o n k v
	r=${r%/}; r=${r#https://}; r=${r#http://}; r=${r#github.com/}
	[[ $r != ./* ]] || r=/results/${r#./}
	# Short forms: 123, OWNER@REF and OWNER#N
	if [[ $r =~ ^#?([0-9]+)$ ]]; then r=hgaiser/$p#${BASH_REMATCH[1]}
	elif [[ $r =~ ^([^/@#]+)([@#].+)$ ]]; then r=${BASH_REMATCH[1]}/$p${BASH_REMATCH[2]}
	fi
	if [[ $r == /* ]]; then
		# ./NAME is under /results in the container
		[ -e "$r/.git" ] || die "'${2#*=}' isn't a git checkout"
		o=local k=local v=$r n=$(basename "$r")
	elif [[ $r =~ ^([^/]+)/([^/#@]+)/pull/([0-9]+) ]]; then
		o=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]} k=pull v=${BASH_REMATCH[3]}
	elif [[ $r =~ ^([^/]+)/([^/#@]+)/(tree|commit)/(.+)$ ]]; then
		o=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]} k=ref v=${BASH_REMATCH[4]}
	elif [[ $r =~ ^([^/]+)/([^/#@]+)#([0-9]+)$ ]]; then
		o=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]} k=pull v=${BASH_REMATCH[3]}
	elif [[ $r =~ ^([^/]+)/([^/#@]+)@(.+)$ ]]; then
		o=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]} k=ref v=${BASH_REMATCH[3]}
	elif [[ $r =~ ^([^/]+)/([^/#@]+)$ ]]; then
		o=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]} k=default v=""
	else
		die "can't read '${2#*=}' as a $p ref (see --help)"
	fi
	n=${n%.git}
	[ -z "${owner[$side/$p]:-}" ] || die "two refs for $p"
	set_ref "$side" "$p" "$o" "$n" "$k" "$v"
	if [ "$side" = test ]; then projects+=("$p"); fi
}

# set_ref SIDE PROJECT OWNER REPO KIND VALUE
set_ref() {
	local key=$1/$2
	owner[$key]=$3 repo[$key]=$4 kind[$key]=$5 value[$key]=$6
	case $5 in
	pull) label[$key]="#$6" ;;
	ref) label[$key]=$6 ;;
	default) label[$key]="default branch" ;;
	local) label[$key]="checkout $6" ;;
	esac
}

for r in "${refs[@]}"; do parse_ref test "$r"; done
if [ -z "${owner[test/moonshine]:-}" ]; then
	set_ref test moonshine hgaiser moonshine default ""
	projects+=(moonshine)
fi
sides=(test)
if [ $baseline = 1 ]; then
	sides+=(base)
	for r in "${base_refs[@]}"; do parse_ref base "$r"; done
	for p in pixelforge ferriscope; do
		if [ -n "${owner[base/$p]:-}" ] && [ -z "${owner[test/$p]:-}" ]; then
			die "--baseline-$p, but no --$p to compare it with"
		fi
	done
	for p in "${projects[@]}"; do
		[ -n "${owner[base/$p]:-}" ] || set_ref base "$p" hgaiser "$p" default ""
	done
fi
