site := env("XDG_DATA_HOME", home_directory() / ".local/share") / "maki/site/pack/local/start"

default:
    @just --list

test:
    lua tests/run.lua

# Symlink this checkout as a local Maki package
link:
    mkdir -p "{{site}}"
    ln -sfn "{{justfile_directory()}}" "{{site}}/maki-autojournal"

unlink:
    rm -f "{{site}}/maki-autojournal"
