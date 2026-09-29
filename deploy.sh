#!/bin/bash

## usage
# cli usage
# - git diff master feature --name-only | ./deploy.sh hostname staging
# - git diff master feature --name-only | grep -v test | ./deploy.sh hostname staging
# - echo src/Command src/Model/**/*.php config/config.json | ./deploy.sh hostname staging
# - git ls-files src/Command src/Model/**/*.php config/config.json | ./deploy.sh hostname staging
#
# nvim diff mode
# - navigate diffs with "]c" and "[c" (prev/next hunk)
# - "dp" and "do" (diff push/diff obtain) to sync your files
# - switch panes with Ctrl-w + h/l
# - ":xa" ... save and close all panes
# - ":qa" ... do not save and but close all panes
# - ":cq" ... quit whole merging process immedately
#
# expected config file name and format
# - remote_config.sh located in the root project folder, as it marks the root of the project
# - script is given cli parameters to identify the target
# - needs to provide the variables HOST, USER, CWD
# - can provide the variable PORT
# - contents for example:
#   #!/bin/sh
#   case "$1" in
#       prod*)
#           HOST=yourproductionhost
#           USER=yourproductionuser
#           CWD=yourproductionpath
#           PORT=yourproductionport_defaults_to_22;;
#       stag*)
#           HOST=yourstaginghost
#           USER=yourstaginguser
#           CWD=yourstagingpath
#           PORT=yourstagingport_default_to_22;;
#   esac;;

## TODOs
# TODO do not upload/skip merge of single file by ":cq"? as in proceed with the next one?
# TODO provide diff overview before actually uploading?
# - the issue is when piping stuff into the script, we cannot "read" from stdin, as in the script will not halt
#   one way to make it work is to add stuff as a parameter. then "read" will halt the script
#   a) ./deploy.sh 2 hostname staging $(git diff master^1 master --name-only) # "2" as in 2 parameters are for remote selection
#   b) ./deploy.sh src/Command/*
#   printf '%s\n\r' "${@}" # it does split by space and newline
#   read sepp
# - create a diff with "diff", possibly pipe it to vim, so we can accept/decline with :x/:c
#   - we would need to keep/get the original remote files
# TODO another way to specify remotes (to go along with the "read from stdin not working")
#   a) ./deploy.sh hostname staging
#   b) ./deploy.sh --remote="hostname staging"
#   c) ./deploy.sh --staging
#   d) ./deploy.sh # menu pops up that read from config
#   e) ./deploy.sh "hostname staging"   # if there are 2 required, put them insie "
# TODO allow for nvim wrapper
# - be careful about the exit code logic currently in place
# TODO do a final check if everything we specified got uploaded?
# TODO just upload new files? without bringing up the editor?

echo "current directory is $PWD"
TEMP_DIR=$(mktemp -d)
echo "working directory is $TEMP_DIR"

# adjust working directory to the actual project root
currentDirectory=$PWD
# TODO recover if no "config" file can be found in the whole path
while [ ! -f "$currentDirectory/remote_config.sh" ]; do
    currentDirectory=${currentDirectory%/*}
    if [ ! -n "$currentDirectory" ]; then
        echo "no config file found. exiting..."
        exit
    fi
done
dir_offset=${PWD#"$currentDirectory"} # w/o "/" because if $PWD == $currentDirectory, then there is no trailing "/" and thus, the $dir_offset would be $PWD which is incorrect
dir_offset=${dir_offset#/}
[ -z "$dir_offset" ] && dir_offset='.'
cd $currentDirectory

source remote_config.sh "$@"
remote_dir="${CWD%/}/"
remote_host_and_basepath="$USER@$HOST:$remote_dir"
PORT=${PORT:-22}


# Helper function to always get the same local filename for remote files
function get_temp_file_name() {
    file_name=${1##*/}
    name="${file_name%.*}"
    extension="${file_name##*.}"
    temp_file="${TEMP_DIR}/${temp_path}/${name}_remote.${extension}"
    temp_file_checksum="${TEMP_DIR}/${temp_path}/${name}_remote.sha1"
}

function upload() {
    temp_path=$1
    echo "-----upload-----"
    get_temp_file_name $2
    # - only if the file exists locally (ie. if a new file has been selected to be uploaded, as in nvim -d created the file)
    # - only if the checksum is different from the original
    [ -s $temp_file ] && echo $(cat $temp_file_checksum) $temp_file | sha1sum -c --status --ignore-missing
    if [ $? -ne 0 ] && [ -s $temp_file ]; then
        echo "  reuploading..."

        # create remote directories if they do not exist
        ssh $USER@$HOST -p $PORT mkdir -p $remote_dir/$temp_path

        # only upload if checksum of file before merge matches
        # - upload into temporary file to minimize race condition time window
        scp -P $PORT "$temp_file" "$remote_host_and_basepath$file.tmp"

        # - check checksum and rename
        #echo "ssh $HOST echo '$checksum $remote_dir/$file' | sha1sum -c --ignore-missing --status && mv $remote_dir/$file.tmp $remote_dir/$file"

        # ignore checksum if the file has not been on the remote
        if [ -f "$temp_file_checksum" ]; then
            checksum=$(cat $temp_file_checksum)
            ssh "$USER@$HOST" -p $PORT "echo '$checksum $remote_dir/$file' | sha1sum -c --ignore-missing --status && mv $remote_dir/$file.tmp $remote_dir/$file" || { echo "checksum did not match or something!" >&2; exit 1; }
        else
            ssh "$USER@$HOST" -p $PORT mv "$remote_dir/$file.tmp" "$remote_dir/$file" || { echo "checksum did not match or something!" >&2; exit 1; }
        fi
    elif [ ! -s $temp_file ]; then
        # TODO actually, this happens always if something is not deployed
        # - is it an issue? we might need to catch the error of the remote rm? or let it fail silently?
        echo "  TODO ssh $HOST -p '$PORT' 'rm -r $remote_dir/$file'"
        #ssh $HOST 'rm -r $remote_dir/$file'
    else
        echo "  nothing changed. uploading is not necessary."
    fi
    echo "------done------"
}

# Read from stdin (piped input) line by line and respect space as a delimiter
# use cases
# - git diff master feature -> newline separated
# - src/path/ -> relative folder path
# - src/path/* -> relative files path (expanded by the shell)
# - src/path/file -> relative file path
while IFS=' ' read -r line; do
    for item in $line; do
        items+=("$item")
    done
done

# gathering phase
for item in "${items[@]}"; do
    # create local directory, we will need it anyways
    if [[ $item == */* ]]; then
        temp_path=$dir_offset/${item%/*}
    else
        temp_path="$dir_offset/."
    fi
    mkdir -p "$TEMP_DIR/$temp_path"

    # process directories
    if [[ $item == */ ]]; then
        # locally
        while IFS= read -r -d '' f; do
            files+=("$f")
        done < <(find "$dir_offset/$item" -type f -print0)

        # remote

        # - fetch everything from remote and put it into our working directory
        rsync -e "ssh -p $PORT" -r "$remote_host_and_basepath/$dir_offset/$item" "$TEMP_DIR/$item" & # scp did not fetch the correct folder structure

        # - add everything to the files queue so it can be processed
        while IFS= read -r -d '' f; do
            # rename all files to include the "_remote" marker string
            get_temp_file_name $f
            mv $f $temp_file
            files+=(${f#"$TEMP_DIR/"})
        done < <(find "$TEMP_DIR" -type f -print0)

        # - deduplicate
        readarray -t files < <(printf '%s\n' "${files[@]}" | sort -u)
    # process files
    else
        files+=("$dir_offset/$item")

        get_temp_file_name $item
        rsync -e "ssh -p $PORT" -r "$remote_host_and_basepath/$dir_offset/$item" "$temp_file" & # scp did not fetch the correct folder structure
    fi
done
wait

echo
echo 'to be synced:'
for item in ${files[@]}; do
    echo "  $item"
done

# do the actual merge
echo
echo 'going to process each file:'
for file in "${files[@]}"; do
    # download from remote
    echo "- $file"

    temp_path=$(dirname $file)

    # - construct local filename of remote file
    get_temp_file_name $file

    # - fetch
    [ -s $temp_file ] && sha1sum $temp_file | cut -f 1 -d " " > $temp_file_checksum

    # diff (only if file is changed)
    if ! diff -q $file $temp_file &> /dev/null; then
        nvim -d $file $temp_file < /dev/null || { echo "ABORTED by user"; exit 1; }
        echo "  merged"
    else
        echo "  skipping because there is nothing to merge"
    fi

    # upload again
    upload $temp_path $file &
done
wait
