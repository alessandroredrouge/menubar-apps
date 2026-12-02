# System Stats

CPU, GPU, memory and disk use in the menu bar, as two small lines: `CPU 19% GPU 3%` over `RAM 84% SSD 53%`.
Click it for the details: CPU load, memory used and swap, disk used and free, and "Open Activity Monitor".

![System Stats](../docs/system-stats.png)

- **CPU:** processor time of all cores since the previous reading, every 2 seconds.
- **GPU:** the "Device Utilization %" the graphics driver publishes (IOAccelerator).
- **RAM:** memory used as Activity Monitor counts it (app memory, wired and compressed) of the total.
- **SSD:** space used on the startup disk, counting space macOS can free as free.

No permission is needed.

```bash
./build.sh
```

Installs `~/Applications/System Stats.app`, starts it now and at every login. `--check` prints the readings.
