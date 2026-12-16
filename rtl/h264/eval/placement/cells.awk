/^      "cells": \{/ {f=1; next}
f && /^      \}/ {f=0}
f && /^        "[^"]*": \{/ { match($0,/"[^"]*"/); name=substr($0,RSTART+1,RLENGTH-2); next }
f && /"NEXTPNR_BEL":/ { match($0,/: "[^"]*"/); b=substr($0,RSTART+3,RLENGTH-4); print name "\t" b }
