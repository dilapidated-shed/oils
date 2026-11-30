#### file actions include directories and directory actions omit non-directories
mkdir -p paths/branch paths/berry
touch paths/bell paths/other
compgen -f paths/b | sort
echo --
compgen -A directory paths/b | sort
## STDOUT:
paths/bell
paths/berry
paths/branch
--
paths/berry
paths/branch
## END

#### repeated actions yield duplicate decorated matches before the word list
mkdir -p paths/match
compgen -W 'paths/more' -f -d -A file -A directory -P '[' -S ']' paths/m
## STDOUT:
[paths/match]
[paths/match]
[paths/match]
[paths/match]
[paths/more]
## END

#### relative completion keeps the supplied spelling and includes hidden names
mkdir paths
touch 'paths/a note' paths/.hidden
compgen -f paths/ | sort
echo --
compgen -f ./paths/a
compgen -f paths/../paths/.
## STDOUT:
paths/.hidden
paths/a note
--
./paths/a note
paths/../paths/.hidden
## END

#### absolute completion returns the full pathname
mkdir paths
touch paths/note.txt
actual=$(compgen -f "$PWD/paths/no")
test "$actual" = "$PWD/paths/note.txt"

#### missing directories and non-directory prefixes produce no matches
touch regular
mkdir -p paths/match
compgen -f nonexistent/m
echo missing=$?
compgen -A file regular/m
echo regular=$?
compgen -d reg
echo no-directory=$?
compgen -f paths//m
echo doubled-slash=$?
## STDOUT:
missing=1
regular=1
no-directory=1
doubled-slash=1
## END

#### directory completion follows directory symlinks and skips dangling ones
mkdir -p paths/real
touch paths/real/inside
ln -s real paths/link
ln -s missing paths/lost
compgen -d paths/l
echo --
compgen -A file paths/l | sort
echo --
compgen -f paths/link/
## STDOUT:
paths/link
--
paths/link
paths/lost
--
paths/link/inside
## END

#### plusdirs candidates are appended without decorations
mkdir -p paths/match
touch paths/memo
compgen -P '[' -S ']' -o plusdirs -W 'paths/more paths/other' paths/m
## STDOUT:
[paths/more]
paths/match
## END

#### fallback actions work on their own and skip decorations
mkdir -p paths/match
touch paths/memo
compgen -P '[' -S ']' -o default paths/m | sort
echo --
compgen -P '[' -S ']' -o dirnames paths/m
echo --
compgen -o default -o dirnames -W 'paths/more' paths/m
## STDOUT:
paths/match
paths/memo
--
paths/match
--
paths/more
## END

#### plusdirs matches do not suppress fallback actions
mkdir -p paths/match
compgen -o dirnames -o plusdirs -o default -W other paths/m
## STDOUT:
paths/match
paths/match
paths/match
## END

#### plusdirs needs a primary or fallback and a later +o disables it
mkdir -p paths/match
compgen -o plusdirs paths/m
echo usage=$?
compgen -o plusdirs +o plusdirs -W paths/more paths/m
compgen -o default +o default -W other paths/m
echo disabled=$?
## STDOUT:
usage=2
paths/more
disabled=1
## END
