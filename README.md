
# MusicName

This plugin prints the names of music played on maps to chat based on a config file.

## Config Formatting

The plugin reads configs in the format below under `/sourcemod/configs/musicname/<mapname>.cfg`. For sample configs, you can refer to my other [Music-Names](https://github.com/notkoen/music-names) repository.

> [!CAUTION]
> File extensions must be **included** *(such as `.mp3`)* for music to be detected

> [!CAUTION]
> File names must be **lowercase**

```yaml
"music"
{
    "filename.mp3" "Artist - Title"
    "level1_boss.mp3" "Pendulum - The Tempest (Live at Brixton Academy)"
    "level2_boss.mp3" "Pendulum - Slam"
}
```

### One file with several songs

Some maps play a single music file that chains several songs. Give that file a section instead of a title: each key is the time the song starts in the file (`m:ss`, `h:mm:ss` or seconds, decimals allowed in the last part, such as `1:47.5`), each value the song's title.

```yaml
"music"
{
    "ze_santa_prison_escape_music.mp3"
    {
        "0:00"  "Marc Dall'Anese - Soul Christmas"
        "1:47"  "Flood Escape 2 OST - Lobby Winter Theme, Christmas Lobby"
        "3:56"  "Team Super Heroe - Dulce Navidad"
    }
}
```

The plugin starts a clock when the file starts playing and announces each song when its time comes; `!np` gives the song playing now. Volume and fade inputs do not restart the clock, a pitch input changes its speed, and the clock stops when the file is stopped, when another named song starts, at round start and at map end. Before the first time listed, nothing is announced.
