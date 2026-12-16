step "$actor" seed
step "$actor" first
step "$peer" join
step "$actor" respond
step "$peer" confirm
step "$actor" offlineRestore
step "$peer" changes
step "$actor" offlineUndo
step "$actor" reconnect
step "$peer" lost
step "$actor" readLost
step "$peer" retry
step "$actor" finalActor
step "$peer" finalPeer
step "$actor" disable
step "$peer" whileOff
if [[ -n ${REOPEN_CASE:-} ]]; then
    if [[ $REOPEN_CASE == Edits ]]; then
        step "$actor" finalReEdits
        step "$actor" finalReCheck
    else
        step "$actor" "merge$REOPEN_CASE"
        step "$actor" finalReActor
    fi
    step "$peer" finalRePeer
    step "$peer" finalReDisk
    return
fi
step "$actor" offRestore
step "$actor" offUndo
step "$peer" finalIndependent
