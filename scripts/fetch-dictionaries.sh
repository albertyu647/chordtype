#!/bin/zsh
# Downloads SymSpell's English word and word-pair frequency lists (MIT, ~6.5 MB) next to build.sh.
set -e
cd "${0:A:h}/.."
BASE=https://raw.githubusercontent.com/wolfgarbe/SymSpell/master/SymSpell
curl -fL -o words.txt   $BASE/frequency_dictionary_en_82_765.txt
curl -fL -o bigrams.txt $BASE/frequency_bigramdictionary_en_243_342.txt
wc -l words.txt bigrams.txt
