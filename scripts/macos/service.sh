# shellcheck shell=bash
# What install.sh, update.sh and remove.sh have in common. They run as root, started by somebody whose programs and
# files an agent may have changed. So:
#
# - Only `tool` reads or changes the system, with full paths and an empty environment. PATH leads nowhere, so nothing
#   else can start a program. Tests replace `tool`.
# - No here-documents: bash writes them to files in TMPDIR, which may belong to the person.
# - No Python, Swift, git or otool: on macOS they start what is in Xcode's folder, which may belong to a person.
# - First everything is looked at and a list of steps is made. Then it asks. Then it does the steps, up to the first
#   that fails. Running it again goes on from there.

set -uf
umask 077
# shellcheck disable=SC2123
PATH=/var/empty
IFS=$' \t\n'

NAME=_photonmail
LABEL=co.sstools.PhotonMail
HOME_FOLDER=/Library/PhotonMail
PROGRAM=$HOME_FOLDER/bin/photonmail
SCRIPTS=$HOME_FOLDER/scripts
PLIST=/Library/LaunchDaemons/$LABEL.plist
CONFIGURATION_FOLDER=/private/etc/photonmail
CONFIGURATION=$CONFIGURATION_FOLDER/photonmail.json
DATA=/private/var/db/photonmail
LOG_FOLDER=/private/var/log/photonmail
LOG=$LOG_FOLDER/photonmail.log

# shellcheck disable=SC2034
CONFIGURATION_TEXT='{
  "version": 1,
  "dataFolder": "'$DATA'",
  "listen": {"address": "127.0.0.1", "port": 8143},
  "groups": {},
  "accounts": {},
  "roles": {},
  "agents": {}
}
'

# - It starts again after a crash and after an error, but not more often than every 30 seconds. So long can the system
#   keep the port. After SIGTERM it ends without an error and stays stopped.
# - A message on its way has 10 seconds to get its result, so it is killed only after 30.
# - No core files, because they could have a password in them. NumberOfFiles isn't here: for a service of the system it
#   would change the limit of the whole Mac. PhotonMail raises its own.
# - 63 is 077.
# shellcheck disable=SC2034
PLIST_TEXT='<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>'$LABEL'</string>
  <key>ProgramArguments</key>
  <array>
    <string>'$PROGRAM'</string>
    <string>serve</string>
    <string>--config</string><string>'$CONFIGURATION'</string>
    <string>--log</string><string>'$LOG'</string>
  </array>
  <key>UserName</key><string>'$NAME'</string>
  <key>GroupName</key><string>'$NAME'</string>
  <key>WorkingDirectory</key><string>/</string>
  <key>Umask</key><integer>63</integer>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ExitTimeOut</key><integer>30</integer>
  <key>SoftResourceLimits</key><dict><key>Core</key><integer>0</integer></dict>
  <key>HardResourceLimits</key><dict><key>Core</key><integer>0</integer></dict>
</dict>
</plist>
'

# The only function that starts programs or writes files.
tool() {
    local name=$1
    shift
    case $name in
        uid) printf '%s\n' "$EUID"; return ;;
        # Never into a file that is there already.
        write) (set -C; printf '%s' "$2" > "$1"); return ;;
        acl) set -- /bin/ls -lde "$@" ;;
        sha256) set -- /usr/bin/openssl dgst -sha256 -r "$@" ;;
        as-service) set -- /usr/bin/sudo -n -u "$NAME" -- "$@" ;;
        cat | chmod | cp | mkdir | mv | rm | sleep | launchctl) set -- "/bin/$name" "$@" ;;
        dscl | grep | od | pgrep | stat | sw_vers) set -- "/usr/bin/$name" "$@" ;;
        chown) set -- /usr/sbin/chown "$@" ;;
        *) printf '%s\n' "no tool $name" >&2; return 1 ;;
    esac
    /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME=/var/empty LC_ALL=C "$@"
}

say() { printf '%s\n' "$*"; }
refuse() {
    printf '%s: %s\n' "$VERB" "$*" >&2
    say "Nothing was changed." >&2
    exit 1
}

# MARK: Looking

# Sets KIND to missing, unreadable, file, folder, link or other, and OWNER, GROUP, MODE (octal) and IS_OPEN, which
# says whether an access control list allows anything. Follows no link at the end of the path.
look() {
    local text bits line
    KIND=missing OWNER='' GROUP='' MODE='' IS_OPEN=no
    if ! text=$(tool stat -f '%p %u %g' "$1" 2>&1); then
        case $text in
            *'No such file or directory'*) return ;;
            *'Permission denied'*) KIND=unreadable; return ;;
            *) refuse "can't look at $1: $text" ;;
        esac
    fi
    read -r bits OWNER GROUP < <(printf '%s\n' "$text")
    case $bits$OWNER$GROUP in '' | *[!0-9]*) refuse "can't look at $1: $text" ;; esac
    bits=$((8#$bits))
    case $((bits & 8#170000)) in
        $((8#100000))) KIND='file' ;;
        $((8#040000))) KIND=folder ;;
        $((8#120000))) KIND='link' ;;
        *) KIND=other ;;
    esac
    printf -v MODE '%o' $((bits & 8#7777))
    text=$(tool acl "$1") || refuse "can't look at the access control list of $1"
    while read -r line; do
        case $line in [0-9]*:*' allow '*) IS_OPEN=yes ;; esac
    done < <(printf '%s\n' "$text")
}

# Every folder on the way to and with $1 must be there and belong to root, and only root may write to it. Then nobody
# else can have put anything on the way, and nothing on it can be exchanged.
check_way() {
    local rest=${1#/} place=/
    while :; do
        look "$place"
        [ "$KIND" = folder ] || refuse "$place isn't a folder ($KIND)"
        [ "$OWNER" = 0 ] || refuse "$place must belong to root, but it belongs to user ID $OWNER"
        [ $((8#$MODE & 8#022)) = 0 ] && [ "$IS_OPEN" = no ] || refuse "$place can be changed by others than root"
        [ -n "$rest" ] || return 0
        place=${place%/}/${rest%%/*}
        case $rest in */*) rest=${rest#*/} ;; *) rest='' ;; esac
    done
}

# The value for the name $2 in the output $1 of `dscl . -list`. Fails if it isn't there.
value() {
    local name value
    while read -r name value; do
        [ "$name" = "$2" ] && { printf '%s' "$value"; return 0; }
    done < <(printf '%s\n' "$1")
    return 1
}

# Whether another name than ours has the value $2 in the list $1.
others_have() {
    local name value
    while read -r name value; do
        [ "$name" != $NAME ] && [ "$value" = "$2" ] && return 0
    done < <(printf '%s\n' "$1")
    return 1
}

list() { tool dscl . -list "$@" || refuse "can't read the users and groups of this Mac"; }

is_loaded() {
    tool launchctl print "system/$LABEL" > /dev/null 2>&1
    case $? in 0) return 0 ;; 113) return 1 ;; *) return 2 ;; esac
}

# MARK: The plan

# What each step says, and the function that does it with its arguments, which have no spaces in them.
SAID=()
DOES=()
UNSEEN=()
step() {
    SAID[${#SAID[@]}]=$1
    shift
    DOES[${#DOES[@]}]=$*
}

# Sets USER_ID and GROUP_ID, which may be of a user and group that the steps make.
plan_identity() {
    local users groups user_ids user_groups group_ids key wanted id text
    users=$(list /Users) || exit 1
    groups=$(list /Groups) || exit 1
    user_ids=$(list /Users UniqueID) || exit 1
    user_groups=$(list /Users PrimaryGroupID) || exit 1
    group_ids=$(list /Groups PrimaryGroupID) || exit 1

    # An ID that is free for both. Those below 500 aren't shown at the login, and Apple's are lower.
    id=499
    while others_have "$user_ids" $id || others_have "$group_ids" $id || others_have "$user_groups" $id; do
        id=$((id - 1))
        [ $id -ge 450 ] || refuse "no ID from 450 to 499 is free for a user and a group"
    done

    if GROUP_ID=$(value "$group_ids" $NAME); then
        check_id group "$GROUP_ID"
        others_have "$group_ids" "$GROUP_ID" && refuse "another group has the same ID as $NAME, $GROUP_ID"
        others_have "$user_groups" "$GROUP_ID" && refuse "another user is in the group $NAME and could read the configuration"
        for key in GroupMembership GroupMembers NestedGroups; do
            text=$(list /Groups $key) || exit 1
            text=$(value "$text" $NAME) && [ -n "$text" ] && refuse "the group $NAME has members, who could read the configuration: $text"
        done
    else
        GROUP_ID=$id
        value "$groups" $NAME > /dev/null || step "make the group $NAME" make_record Groups
        step "give the group $NAME the ID $GROUP_ID" set_value Groups PrimaryGroupID "$GROUP_ID"
    fi

    if USER_ID=$(value "$user_ids" $NAME); then
        check_id user "$USER_ID"
        others_have "$user_ids" "$USER_ID" && refuse "another user has the same ID as $NAME, $USER_ID"
    else
        USER_ID=$id
    fi
    value "$users" $NAME > /dev/null || step "make the user $NAME, which nobody can log in as" make_record Users
    # The ID last: without it, a user that is only half made can't be used.
    for key in UserShell:/usr/bin/false NFSHomeDirectory:/var/empty 'Password:*' IsHidden:1 "PrimaryGroupID:$GROUP_ID" "UniqueID:$USER_ID"; do
        wanted=${key#*:} key=${key%%:*}
        text=$(list /Users "$key") || exit 1
        [ "$(value "$text" $NAME)" = "$wanted" ] || step "set $key of the user $NAME to $wanted" set_value Users "$key" "$wanted"
    done
}

check_id() {
    case $2 in '' | *[!0-9]*) refuse "the $1 $NAME has the ID $2" ;; esac
    [ "$2" -ge 1 ] && [ "$2" -le 499 ] || refuse "the $1 $NAME has the ID $2, but that of a system $1 is from 1 to 499"
}

# plan_folder <path> <owner> <group> <mode>
plan_folder() {
    look "$1"
    case $KIND in
        missing) step "make the folder $1, for $(owners "$2" "$3"), mode $4" make_folder "$@"; return ;;
        folder) ;;
        unreadable) UNSEEN[${#UNSEEN[@]}]=$1; return ;;
        *) refuse "$1 isn't a folder ($KIND). Move it away first" ;;
    esac
    # Root's own folder may be given to PhotonMail: only root can have made it, maybe in a run that was stopped.
    [ "$OWNER" = "$2" ] || [ "$OWNER" = 0 ] ||
        refuse "$1 belongs to user ID $OWNER and not to $(owners "$2" "$3"). Find out why, and move it away first"
    plan_access "$@"
}

# The owner, group, mode and list of what `look` has just seen.
plan_access() {
    [ "$OWNER:$GROUP" = "$2:$3" ] || step "give $1 to $(owners "$2" "$3")" set_owner "$1" "$2:$3"
    [ "$MODE" = "$4" ] || step "change the mode of $1 from $MODE to $4" set_mode "$1" "$4"
    [ "$IS_OPEN" = no ] || step "remove the access control list of $1" remove_list "$1"
}

owners() {
    local user=root group=wheel
    [ "$1" = 0 ] || user=$NAME
    [ "$2" = 0 ] || group=$NAME
    printf '%s' "$user:$group"
}

# plan_text <path> <mode> <variable with the text>: a file of root's that has exactly this text.
plan_text() {
    local text
    look "$1"
    case $KIND in
        missing) step "write $1" put_text "$1" 0:0 "$2" "$3"; return 0 ;;
        file) ;;
        *) refuse "$1 isn't an ordinary file ($KIND). Move it away first" ;;
    esac
    text=$(tool cat "$1" && printf x) || refuse "can't read $1"
    [ "${text%x}" = "${!3}" ] && [ "$OWNER:$GROUP:$MODE:$IS_OPEN" = "0:0:$2:no" ] && return 1
    step "replace $1, which is different" put_text "$1" 0:0 "$2" "$3"
}

plan_configuration() {
    look $CONFIGURATION
    case $KIND in
        missing) step "write a first configuration, $CONFIGURATION, without accounts and agents" put_text $CONFIGURATION "0:$GROUP_ID" 640 CONFIGURATION_TEXT ;;
        unreadable) UNSEEN[${#UNSEEN[@]}]=$CONFIGURATION ;;
        file)
            [ "$OWNER" = 0 ] || refuse "$CONFIGURATION belongs to user ID $OWNER, who could have changed it. Read it, and then: sudo /usr/sbin/chown root $CONFIGURATION"
            plan_access $CONFIGURATION 0 "$GROUP_ID" 640
            ;;
        *) refuse "$CONFIGURATION isn't an ordinary file ($KIND). Move it away first" ;;
    esac
}

hash_of() {
    local text
    text=$(tool sha256 "$1") || return 1
    text=${text%% *}
    [ ${#text} = 64 ] || return 1
    printf '%s' "$text"
}

# Sets NEW_HASH, or leaves it empty if the installed program is the right one.
plan_program() {
    local source=$1 installed magic
    NEW_HASH=''
    look "$source"
    if [ "$KIND" = missing ]; then
        look $PROGRAM
        [ "$IS_PROGRAM_GIVEN" = no ] && [ "$VERB" = install ] && [ "$KIND:$OWNER:$GROUP:$MODE:$IS_OPEN" = file:0:0:755:no ] && return
        refuse "there is no program at $source. Build it first, without sudo: swift build -c release --product photonmail"
    fi
    [ "$KIND" = file ] || refuse "$source isn't an ordinary file ($KIND)"
    # Whoever can change the path could make it lead to a secret file, and the copy can be read by everybody.
    magic=$(tool od -An -tx1 -N4 "$source") || refuse "can't read $source"
    case ${magic//[[:space:]]/} in cffaedfe | cafebabe) ;; *) refuse "$source isn't a program for macOS" ;; esac
    # Those would be looked for in the folder of the tools that built it, which may belong to a person.
    tool grep -q '@rpath/' "$source"
    [ $? = 1 ] || refuse "$source needs libraries that aren't part of macOS"
    NEW_HASH=$(hash_of "$source") || refuse "can't read $source"

    look $PROGRAM
    case $KIND in
        missing) ;;
        file)
            installed=$(hash_of $PROGRAM) || refuse "can't read $PROGRAM"
            [ "$installed:$OWNER:$GROUP:$MODE:$IS_OPEN" = "$NEW_HASH:0:0:755:no" ] && NEW_HASH=''
            ;;
        *) refuse "$PROGRAM isn't an ordinary file ($KIND). Move it away first" ;;
    esac
}

plan_install() {
    local loaded=no is_plist_new=no is_disabled=no text file
    is_loaded
    case $? in 0) loaded=yes ;; 1) ;; *) refuse "can't ask launchd about the service" ;; esac
    for file in /Library/LaunchDaemons /private/etc /private/var/db /private/var/log; do check_way $file; done
    look $PROGRAM
    if [ "$VERB" = update ]; then
        [ "$KIND" = file ] || refuse "PhotonMail isn't installed. Use install.sh"
        look $PLIST
        [ "$KIND" = file ] || refuse "the service isn't installed. Use install.sh"
    fi

    plan_identity
    plan_folder $HOME_FOLDER 0 0 755
    plan_folder $HOME_FOLDER/bin 0 0 755
    plan_folder $SCRIPTS 0 0 755
    plan_folder $CONFIGURATION_FOLDER 0 "$GROUP_ID" 750
    plan_folder $DATA "$USER_ID" "$GROUP_ID" 700
    plan_folder $LOG_FOLDER "$USER_ID" "$GROUP_ID" 700
    plan_configuration
    # These copies can only be changed by root, unlike a checkout.
    plan_text $SCRIPTS/service.sh 644 TEXT_service
    for file in install update remove; do plan_text $SCRIPTS/$file.sh 755 TEXT_$file; done

    plan_program "$SOURCE"
    [ -z "$NEW_HASH" ] || step "copy the program to $PROGRAM.new
      from $SOURCE
      SHA-256 $NEW_HASH" copy_program
    [ -z "$NEW_HASH" ] || step "try the new program as $NAME: it must accept the configuration" try_program

    # Whether the plist differs has to be known before the step that stops the service, but it is written after it.
    local count=${#SAID[@]} plist_said='' plist_does=''
    if plan_text $PLIST 644 PLIST_TEXT; then
        is_plist_new=yes plist_said=${SAID[$count]} plist_does=${DOES[$count]}
        unset "SAID[$count]" "DOES[$count]"
    fi
    if [ "$loaded" = yes ] && [ "$is_plist_new$NEW_HASH" != no ]; then step "stop the service" stop_service; fi
    [ -z "$NEW_HASH" ] || step "put the new program in place" swap_program
    [ "$is_plist_new" = no ] || step "$plist_said" "$plist_does"

    if [ "$loaded" = yes ] && [ "$is_plist_new$NEW_HASH" = no ]; then return; fi
    if [ "$loaded" = no ] && [ "$VERB" = update ]; then
        NOTE="The service is stopped, and update doesn't start it."
        return
    fi
    text=$(tool launchctl print-disabled system) || refuse "can't ask launchd about disabled services"
    case $text in *"\"$LABEL\" => disabled"* | *"\"$LABEL\" => true"*) is_disabled=yes ;; esac
    [ "$is_disabled" = no ] || step "allow the service, which was disabled" enable_service
    step "start the service, now and whenever this Mac starts" start_service
}

plan_remove() {
    local file names
    is_loaded
    case $? in 0) step "stop the service" stop_service ;; 1) ;; *) refuse "can't ask launchd about the service" ;; esac
    for file in /Library/LaunchDaemons /private/etc /private/var/db /private/var/log; do check_way $file; done
    look $PLIST
    [ "$KIND" = missing ] || step "delete $PLIST" delete_file $PLIST
    plan_deletion $HOME_FOLDER "the program and its scripts"
    [ "$DELETES_DATA" = yes ] || return 0
    plan_deletion $CONFIGURATION_FOLDER "the configuration"
    plan_deletion $DATA "the passwords, the send ledger and the audit log"
    plan_deletion $LOG_FOLDER "the output of the service"
    # Not before the files: the next user with this ID would own them.
    for file in Users Groups; do
        names=$(list /$file) || exit 1
        value "$names" $NAME > /dev/null || continue
        case $file in Users) step "delete the user $NAME" delete_record Users ;; *) step "delete the group $NAME" delete_record Groups ;; esac
    done
}

plan_deletion() {
    look "$1"
    case $KIND in
        missing) ;;
        folder) step "delete $1 with everything in it: $2" delete_folder "$1" ;;
        *) refuse "$1 isn't a folder ($KIND). Look at it, and move it away first" ;;
    esac
}

# MARK: The steps

make_record() { tool dscl . -create "/$1/$NAME"; }
set_value() { tool dscl . -create "/$1/$NAME" "$2" "$3"; }
delete_record() { tool dscl . -delete "/$1/$NAME"; }
set_owner() { tool chown -h "$2" "$1"; }
set_mode() { tool chmod "$2" "$1"; }
remove_list() { tool chmod -N "$1"; }
make_folder() { tool mkdir -m "$4" "$1" && tool chown -h "$2:$3" "$1"; }
delete_file() { tool rm -f "$1"; }

# put_text <path> <owner:group> <mode> <variable with the text>: there is always the old file or the whole new one.
put_text() {
    tool rm -f "$1.new" && tool write "$1.new" "${!4}" && tool chown -h "$2" "$1.new" && tool chmod "$3" "$1.new" && tool mv -f "$1.new" "$1"
}

copy_program() {
    local hash
    tool rm -f $PROGRAM.new && tool cp -X "$SOURCE" $PROGRAM.new && tool chown -h 0:0 $PROGRAM.new || return 1
    # From here on nobody else can change it.
    hash=$(hash_of $PROGRAM.new) || return 1
    if [ "$hash" != "$NEW_HASH" ]; then
        tool rm -f $PROGRAM.new
        say "The program was changed after you were asked. Its SHA-256 is now $hash." >&2
        return 1
    fi
    tool chmod 755 $PROGRAM.new
}

try_program() { tool as-service $PROGRAM.new --version && tool as-service $PROGRAM.new check $CONFIGURATION; }
swap_program() { tool mv -f $PROGRAM.new $PROGRAM; }

stop_service() {
    local left=45
    # It can say that this is still going on, so what counts is whether the service is gone.
    tool launchctl bootout "system/$LABEL"
    while :; do
        is_loaded
        case $? in 1) IS_STOPPED=yes; return 0 ;; 2) return 1 ;; esac
        left=$((left - 1))
        [ $left -gt 0 ] || { say "The service doesn't stop." >&2; return 1; }
        tool sleep 1
    done
}

enable_service() { tool launchctl enable "system/$LABEL"; }
start_service() { tool launchctl bootstrap system $PLIST && is_loaded && IS_STOPPED=no; }

# The folder may belong to PhotonMail's user. First it becomes root's, so that nothing in it can be exchanged while it
# is deleted.
delete_folder() {
    local ids id
    ids=$(tool dscl . -list /Users UniqueID) || return 1
    if id=$(value "$ids" $NAME); then
        tool pgrep -U "$id" > /dev/null
        case $? in 1) ;; 0) say "The user $NAME still has a program running." >&2; return 1 ;; *) return 1 ;; esac
    fi
    tool chown -h 0:0 "$1" && tool chmod 700 "$1" && tool rm -rf "$1"
}

# MARK: Doing it

# Tells what was done and what wasn't, and ends.
give_up() {
    local i
    trap '' INT TERM HUP
    say "" >&2
    say "$VERB: STOPPED at step $((CURRENT + 1)): ${SAID[$CURRENT]}" >&2
    if [ "$CURRENT" = 0 ]; then say "Nothing was done before it." >&2; else say "Done before that, and not undone:" >&2; fi
    for ((i = 0; i < CURRENT; i++)); do say "  $((i + 1)). ${SAID[$i]}" >&2; done
    say "This step may be half done. When the cause is gone, run the same command again: it goes on from here." >&2
    [ "$IS_STOPPED" = no ] || [ "$VERB" = remove ] || say "THE SERVICE IS STOPPED NOW. install.sh also starts it again." >&2
    exit 1
}

apply() {
    CURRENT=0 IS_STOPPED=no
    trap give_up INT TERM HUP
    while [ $CURRENT -lt ${#SAID[@]} ]; do
        say "$((CURRENT + 1))/${#SAID[@]} ${SAID[$CURRENT]}"
        # In words: the function and its arguments.
        ${DOES[$CURRENT]} || give_up
        CURRENT=$((CURRENT + 1))
    done
    trap - INT TERM HUP
}

usage() {
    case $VERB in
        remove) say "usage: remove.sh [--plan] [--delete-data]" ;;
        *) say "usage: $VERB.sh [--plan] [--program <path>]" ;;
    esac
}

# main <install, update or remove> <folder of the scripts> <arguments>
main() {
    VERB=$1
    local folder=$2 start=$PWD is_plan=no answer word=yes version file i
    shift 2
    folder=$(cd "$folder" && pwd -P) || exit 1
    IS_PROGRAM_GIVEN=no DELETES_DATA=no NOTE=''
    SOURCE=${folder%/scripts/macos}/.build/release/photonmail
    while [ $# -gt 0 ]; do
        case $VERB:$1 in
            *:--plan) is_plan=yes ;;
            remove:--delete-data) DELETES_DATA=yes word=delete ;;
            install:--program | update:--program)
                [ -n "${2:-}" ] || { usage >&2; exit 2; }
                shift
                SOURCE=$1 IS_PROGRAM_GIVEN=yes
                case $SOURCE in /*) ;; *) SOURCE=$start/$SOURCE ;; esac
                ;;
            *:--help) usage; exit 0 ;;
            *) usage >&2; exit 2 ;;
        esac
        shift
    done
    cd / || exit 1

    version=$(tool sw_vers -productVersion) || refuse "this is only for macOS"
    [ "${version%%.*}" -ge 15 ] || refuse "PhotonMail needs macOS 15 or later"
    if [ $is_plan = no ] && [ "$(tool uid)" != 0 ]; then refuse "this needs sudo. To see what it would do, use --plan"; fi

    if [ "$VERB" = remove ]; then
        plan_remove
    else
        # What is running now is what gets installed. The x keeps the line ends.
        for file in service install update remove; do
            text=$(tool cat "$folder/$file.sh" && printf x) || refuse "can't read $folder/$file.sh"
            printf -v TEXT_$file '%s' "${text%x}"
        done
        plan_install
    fi

    if [ ${#SAID[@]} = 0 ]; then
        say "There is nothing to do."
    else
        say "What $VERB does:"
        for ((i = 0; i < ${#SAID[@]}; i++)); do say "  $((i + 1)). ${SAID[$i]}"; done
    fi
    for ((i = 0; i < ${#UNSEEN[@]}; i++)); do say "Can't be seen without sudo, so there may be more to do: ${UNSEEN[$i]}"; done
    [ -z "$NOTE" ] || say "$NOTE"
    if [ $is_plan = yes ]; then say "Nothing was changed."; return 0; fi
    [ ${#UNSEEN[@]} = 0 ] || refuse "not even root may look at everything"

    if [ ${#SAID[@]} -gt 0 ]; then
        [ "$DELETES_DATA" = no ] || say "PASSWORDS, SEND LEDGER AND AUDIT LOG CAN'T BE BROUGHT BACK. A new ledger starts with the whole budget."
        printf '%s' "Type $word to do this: "
        read -r answer || answer=''
        [ "$answer" = $word ] || { say "Nothing was changed."; return 1; }
        apply
        say "Done."
    fi
    tell_more
}

tell_more() {
    if [ "$VERB" != remove ]; then
        say "Configuration: $CONFIGURATION"
        say "Output:        $LOG"
        [ -n "$NOTE" ] || say "If the service was stopped just now, it can take 30 seconds until it answers."
    elif [ "$DELETES_DATA" = no ]; then
        say "These stay, if they were there, and so do the user and group $NAME that they belong to:"
        say "  $CONFIGURATION_FOLDER (configuration)"
        say "  $DATA (passwords, send ledger, audit log)"
        say "  $LOG_FOLDER (output)"
        say "To delete them too, use --delete-data. Revoke the app password at your mail provider."
    fi
}
