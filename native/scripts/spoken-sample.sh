# 口播验收共用的准备：本机的转写环境和合成的口播样片。smoke-agent.sh（--assistant、--method）和 accept.sh 的 S11 加载，
# 不单独跑。加载前要有 common.sh 和 FFMPEG。

# 中间那句是口误，前后各停 900 毫秒；把「嗯」念成有停顿的一小句，避免被语音段门槛略掉。
SPOKEN_TEXT='今天我想分享一个拍摄视频的小技巧。先把灯放在窗边，然后试着拍一段。[[slnc 900]]嗯，我刚才说错了。[[slnc 900]]接下来调整相机的角度，记得把声音录清楚。最后回看一遍，你就能发现哪些地方还可以做得更好。'

# spoken_prepare <目录>：放好 transcribe/、口播样片.mov 和念的词 口播词.txt。没成就把原因放进 SPOKEN_WHY：没有嗓音返回 75，别的返回 1。
spoken_prepare() {
    local dir="$1" installed
    installed="$(dirname "${TMPDIR%/}")/transcribe.noindex"
    [[ -x "$installed/venv/bin/python" && -d "$installed/models" ]] || { SPOKEN_WHY="缺本机转写环境 ${installed}。"; return 1; }
    /usr/bin/say -v '?' | awk '$1=="Tingting" {seen=1} END {exit !seen}' ||
        { SPOKEN_WHY="blocked，本机没有 Tingting。"; return 75; }
    SPOKEN_WHY="口播样片没合成出来。"
    # 解释器和模型用本机装好的，转写脚本用这份源码里的。
    mkdir "$dir/transcribe" &&
        ln -s "$installed/venv" "$installed/models" "$dir/transcribe/" &&
        ln -s "$NATIVE/Workers/Transcribe" "$dir/transcribe/worker" &&
        ln -s "$FFMPEG" "$dir/transcribe/ffmpeg" &&
        printf '%s' "$SPOKEN_TEXT" >"$dir/口播词.txt" &&
        /usr/bin/say -v Tingting -r 155 -o "$dir/speech.aiff" "$SPOKEN_TEXT" &&
        "$FFMPEG" -nostdin -v error -f lavfi -i 'testsrc=size=640x360:rate=30' -i "$dir/speech.aiff" \
            -af apad=whole_dur=21 -map 0:v -map 1:a -c:v libx264 -pix_fmt yuv420p -c:a pcm_s16le -ar 48000 -ac 1 -shortest \
            "$dir/口播样片.mov" || return 1
    SPOKEN_WHY=""
}
