# ---- 源码清单 ----
# 清单放进全局数组 SOURCES 交回调用方，不经管道：macOS 自带的 /bin/bash 3.2 里，内建的 printf、echo 写管道
# 时被信号（SIGCHLD）打断不重试，清单会被悄悄截断。写的那个进程有子进程在后台、中途退出时就会碰上：原先
# `< <(test_sources)` 里一边 printf，一边还读着套在里面的 `< <(swift_sources)`，Tests/Agent 少过
# Support/Harness.swift，编译报找不到 LineChannel。外部命令的输出用命令替换读（bash 读时遇到打断会重试），再借 here-string 逐行拆开（here-string
# 落在临时文件上，不是管道）。编译前再用 sources_complete 数一遍。

# 目录下全部 .swift（含子目录），按字节序排好，放进 SOURCES。目录不存在时为空。
collect_swift_sources() {
    SOURCES=()
    [ -d "$1" ] || return 0
    local list f
    list="$(find "$1" -type f -name '*.swift' | LC_ALL=C sort)" || return 1
    while IFS= read -r f; do [ -z "$f" ] || SOURCES+=("$f"); done <<<"$list"
}

# 测试目录下的 .swift 放进 SOURCES，但跳过自带 main.swift 的子目录（那是单独的小程序，比如 Tests/App/Launch）。
collect_test_sources() {
    SOURCES=()
    [ -d "$1" ] || return 0
    local mains skip=() all f s
    mains="$(find "$1" -mindepth 2 -name main.swift)" || return 1
    while IFS= read -r f; do [ -z "$f" ] || skip+=("${f%/*}/"); done <<<"$mains"
    collect_swift_sources "$1" || return 1
    all=(${SOURCES[@]+"${SOURCES[@]}"})
    SOURCES=()
    for f in ${all[@]+"${all[@]}"}; do
        for s in ${skip[@]+"${skip[@]}"}; do
            case "$f" in "$s"*) continue 2 ;; esac
        done
        SOURCES+=("$f")
    done
}

# 编译前的防线：SOURCES 的条数和另数一遍的一样多，不一样就报错、返回非零，不静默少文件。另数只用外部命令
# 数到底，和收清单那条路不相干。用法：sources_complete <脚本名> [--tests] <目录> [[--tests] <目录>…]；
# 带 --tests 的那个目录不数自带 main.swift 的子目录（同 collect_test_sources）。
sources_complete() {
    local me="$1" want=0 n tests=0 d
    shift
    for d in "$@"; do
        if [ "$d" = --tests ]; then
            tests=1
            continue
        fi
        if [ ! -d "$d" ]; then
            n=0
        elif [ "$tests" -eq 1 ]; then
            n="$(find "$d" -mindepth 1 -type d -exec test -e '{}/main.swift' ';' -prune \
                -o -type f -name '*.swift' -print | wc -l)"
        else
            n="$(find "$d" -type f -name '*.swift' | wc -l)"
        fi
        want=$((want + n))
        tests=0
    done
    [ "${#SOURCES[@]}" -ne "$want" ] || return 0
    echo "${me}：源码清单只有 ${#SOURCES[@]} 个文件，目录里有 ${want} 个，清单不全，不编。" >&2
    return 1
}

# 旧接口：目录下全部 .swift 按字节序一行一个打到 stdout。写管道的是外部的 sort，不受上面那个问题影响；
# 只留给 package.sh 和 Tests 下两个 bench.sh（别的泳道的文件），新代码用 collect_swift_sources。
swift_sources() {
    [ -d "$1" ] || return 0
    find "$1" -type f -name '*.swift' | LC_ALL=C sort
}
