#!/bin/bash

## usage
# cli usage
# - git diff master feature | ./deploy.sh hostname staging
# - echo src/Command src/Model/**/*.php config/config.json | ./deploy.sh hostname staging
#
# nvim diff mode
# - navigate diffs with "]c" and "[c" (prev/next hunk)
# - "dp" and "do" (diff push/diff obtain) to sync your files
# - switch panes with Ctrl-w + h/l
# - save all with ":xa"
# - do not save all with ":qa"
# - quit whole merging process immedately with ":cq"

## TODOs
# TODO do not upload/skip merge of single file by ":cq"? as in proceed with the next one?
# delete remote files? - how do we tell the script to sync a file that is no longer there locally?
# - normal files are kind of handled. require the operator to obtain the local changes so the file is empty.
#   iff the file is empty, it will be removed from remote
# - directories
#   - removes all the files but leaves the directory structure in place, just as PHPStorm does
# TODO provide diff overview before actually uploading?
# - the issue is when piping stuff into the script, we cannot "read" from stdin, as in the script will not halt
#   one way to make it work is to add stuff as a parameter. then "read" will halt the script
#   a) ./deploy.sh 2 hostname staging $(git diff master^1 master --name-only) # "2" as in 2 parameters are for remote selection
#   b) ./deploy.sh src/Command/*
#   printf '%s\n\r' "${@}" # it does split by space and newline
#   read sepp
# - create a diff with "diff", possibly pipe it to vim, so we can accept/decline with :x/:c
#   - we would need to keep/get the original remote files
# TODO another way to specify remotes
#   a) ./deploy.sh hostname staging
#   b) ./deploy.sh --remote="hostname staging"
#   c) ./deploy.sh --staging
#   d) ./deploy.sh # menu pops up that read from config
# TODO allow for nvim wrapper
# - be careful about the exit code logic currently in place
# TODO respect .gitignore?
# TODO do a final check if everything we specified got uploaded?


TEMP_DIR=$(mktemp -d)
echo "working directory is $TEMP_DIR"

remote_host_and_basepath=$(./remote_wo_ssh.sh "$@")
echo "remote host:basepath is $remote_host_and_basepath"

HOST=${remote_host_and_basepath%:*}
remote_dir=${remote_host_and_basepath##*:}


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
    # process directories
    if [[ $item == */ ]]; then
        # locally
        while IFS= read -r -d '' f; do
            files+=("$f")
        done < <(find "$item" -type f -print0)

        # remote
        # TODO deduplicate
        # - create local directory
        if [[ $item == */* ]]; then
            temp_path=${item%/*}
            mkdir -p "$TEMP_DIR/$temp_path"
        else
            temp_path="."
        fi

        # - fetch everything from remote and put it into our working directory
        rsync -r "$remote_host_and_basepath/$item" "$TEMP_DIR/$item" # scp did not fetch the correct folder structure

        # - add everything to the files queue so it can be processed
        while IFS= read -r -d '' f; do
            file_name=$(basename $f)
            name="${file_name%.*}"
            extension="${file_name##*.}"
            temp_file="${TEMP_DIR}/${temp_path}/${name}_remote.${extension}"
            mv $f $temp_file
            files+=(${f#"$TEMP_DIR/"})
        done < <(find "$TEMP_DIR" -type f -print0)

        # - deduplicate
        readarray -t files < <(printf '%s\n' "${files[@]}" | sort -u)
    # process files
    else
        files+=("$item")

        # TODO deduplicate
        if [[ $item == */* ]]; then
            temp_path=${item%/*}
            mkdir -p "$TEMP_DIR/$temp_path"
        else
            temp_path="."
        fi

        file_name=${item##*/}
        name="${file_name%.*}"
        extension="${file_name##*.}"
        temp_file="${TEMP_DIR}/${temp_path}/${name}_remote.${extension}"
        rsync -r "$remote_host_and_basepath/$item" "$temp_file" # scp did not fetch the correct folder structure
    fi
done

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
    file_name=$(basename $file)
    name="${file_name%.*}"
    extension="${file_name##*.}"
    temp_file="${TEMP_DIR}/${temp_path}/${name}_remote.${extension}"
    temp_file_checksum="${TEMP_DIR}/${temp_path}/${name}_remote.sha1"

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
    # - only if the file exists locally (ie. if a new file has been selected to be uploaded, as in nvim -d created the file)
    # - only if the checksum is different from the original
    [ -s $temp_file ] && echo $(cat $temp_file_checksum) $temp_file | sha1sum -c --status --ignore-missing
    if [ $? -ne 0 ] && [ -s $temp_file ]; then
        echo "  reuploading..."

        # create remote directories if they do not exist
        ssh $HOST mkdir -p $remote_dir/$temp_path

        # only upload if checksum of file before merge matches
        # - upload into temporary file to minimize race condition time window
        scp "$temp_file" "$remote_host_and_basepath$file.tmp"

        # - check checksum and rename
        checksum=$(cat $temp_file_checksum)
        ssh $HOST "echo '$checksum $remote_dir/$file' | sha1sum -c --ignore-missing --status && mv $remote_dir/$file.tmp $remote_dir/$file" || { echo "checksum did not match or something!" >&2; exit 1; }
    elif [ ! -s $temp_file ]; then
        # TODO actually, this happens always if something is not deployed
        # - is it an issue? we might need to catch the error of the remote rm? or let it fail silently?
        ssh $HOST "rm -r $remote_dir/$file"
    else
        echo "  nothing changed. uploading is not necessary."
    fi
done
