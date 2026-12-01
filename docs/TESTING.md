# Hardware test checklist

Use this to check a build against a real mouse, or to report how your mouse behaves.
Logs from the LED test and from every flash run are written to `~/Library/Logs/INZONE/`; attach them to bug reports.

The mouse falls asleep after a few idle minutes. When a command says the mouse isn't reachable, move the mouse and run the command again.

## 1. Basics

```sh
inzone devices   # USB interfaces and report descriptors
inzone status    # firmware versions, battery, and the settings of every profile
inzone firmware  # installed firmware compared with what Sony's server offers
```

## 2. LED

```sh
inzone led-test
```

The tool runs six experiments and asks after each one whether the LED did anything:

1. switch to profile 2 and back
2. re-select the active profile
3. red, green, then blue, 3 seconds each
4. red, then a profile switch
5. brightness 0
6. blinking

On a Mouse-A with firmware 1.1.1.0, the colour changes, brightness 0 and blinking were all visible, also with the cable connected.

## 3. Settings survive a power cycle

```sh
inzone persist-test
```

Run it over the dongle, with the cable unplugged:

1. It saves a test DPI.
2. It blinks the LED green three times. That is the signal to turn the mouse off with its switch, wait 5 seconds, turn it back on, and move it.
3. It checks the setting survived (`PASS`) and restores your original settings.

## 4. Firmware

See the firmware section of the [README](../README.md). Always do a dry run first:

```sh
inzone flash mouse --dry-run    # mouse on its USB-C cable
inzone flash dongle --dry-run
```
