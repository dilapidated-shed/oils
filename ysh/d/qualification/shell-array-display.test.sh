#!/usr/bin/env grease

#### sparse indexed display orders occupied indices numerically and preserves bytes
shopt -s ysh:upgrade
declare -a sparse=()
sparse[10]=$'bad \xff'
sparse[2]=
sparse[0]=$'A\nB'
pp value (sparse)
pp test_ (sparse)
## STDOUT:
(BashArray [0]=$'A\nB' [2]='' [10]=$'bad \xff')
{"type":"BashArray","data":{"0":"A\nB","2":"","10":b'bad \yff'}}
## END

#### nested display preserves associative insertion order and chooses separate layouts
shopt -s ysh:upgrade
declare -a sparse=([0]=$'A\nB' [2]='' [10]=$'bad \xff')
declare -A assoc=(['z z']=$'it\'s\\' [' a']='μ' [m]=$'\xff')
pp value ({pair:[sparse, assoc]})
pp test_ ({pair:[sparse, assoc]})
## STDOUT:
(Dict)
{
    pair: [
        (BashArray [0]=$'A\nB' [2]='' [10]=$'bad \xff'),
        (BashAssoc ['z z']=$'it\'s\\' [' a']='μ' ['m']=$'\xff')
    ]
}
(Dict)   {"pair":[{"type":"BashArray","data":{"0":"A\nB","2":"","10":b'bad \yff'}},{"type":"BashAssoc","data":{"z z":"it's\\"," a":"μ","m":b'\yff'}}]}
## END

#### JSON and J8 retain typed wrappers and apply their own byte encoding
shopt -s ysh:upgrade
declare -a sparse=([3]=$'\xff')
declare -A assoc=(['qué']=$'\xff')
json write ([sparse, assoc]; space=0)
json8 write ([sparse, assoc]; space=2)
## STDOUT:
[{"type":"BashArray","data":{"3":"�"}},{"type":"BashAssoc","data":{"qué":"�"}}]
[
  {
    "type": "BashArray",
    "data": {
      "3": b'\yff'
    }
  },
  {
    "type": "BashAssoc",
    "data": {
      "qué": b'\yff'
    }
  }
]
## END

#### ASDL preserves associative data and cell display exposes raw flags and targets
shopt -s ysh:upgrade
declare -A data=(['z z']='Z' [Alpha]='A' [last]='')
declare -rx flags=42
declare -n alias_name=data
declare -n bare
pp asdl_ (data)
pp cell_ flags alias_name bare data
pp -- cell_ alias_name
declare -ax lines=([5]='five' [2]='two')
pp cell_ lines
## STDOUT:
(value.BashAssoc d:{"z z" Z Alpha A last ""})
flags = (Cell exported:T readonly:T nameref:F val:(value.Str s:42))
alias_name = (Cell exported:F readonly:F nameref:T val:(value.Str s:data))
bare = (Cell exported:F readonly:F nameref:T val:(value.Undef))
data = (Cell
  exported:F
  readonly:F
  nameref:F
  val:(value.BashAssoc d:{"z z" Z Alpha A last ""})
)
alias_name = (Cell exported:F readonly:F nameref:T val:(value.Str s:data))
lines = (Cell
  exported:T
  readonly:F
  nameref:F
  val:(value.BashArray d:{2 two 5 five} max_index:5)
)
## END

#### sparse index ordering accepts keys beyond the signed 64-bit range
shopt -s ysh:upgrade
declare -a arr=()
arr[9223372036854775807+1]=a
arr[1]=b
pp value (arr)
pp test_ (arr)
## STDOUT:
(BashArray [1]='b' [9223372036854775808]='a')
{"type":"BashArray","data":{"1":"b","9223372036854775808":"a"}}
## END
