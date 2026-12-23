# The main PC sets up a new PC through a door

The main PC has no way into a new PC.
So a door on the main PC lets one new PC in.
You run this line on the main PC.

```bash
bash bin/install_yoga_door.sh
```

The script starts the door as a job that `systemd` runs for the user.
It prints one line with a code.
You type that line on the new PC as your own user.

```bash
curl 192.168.1.10:7411/y | sudo bash -s 123456
```

The line does these things on the new PC.

- It turns `sshd` on and lets the key of the main PC log in.
- It gives your user `sudo` with no password while the main PC works.
- It keeps the PC on with the lid shut.
- It proves that it has the code, and it never sends the code.

The door then pins the `ssh` host key of the new PC and shuts.
It lets one PC in, and ten wrong codes lock it.
It starts one `Claude` session on the main PC.
That session runs `run_all.sh` on the new PC and checks each stage.
It copies the `GitHub` sign-in and the `Claude` sign-in with `setup/yoga_signin_copy.sh`.
The script sends each sign-in through a pipe into `ssh`.
It puts no sign-in in a command line.
It keeps no sign-in in a file on the main PC.
It prints no sign-in.
At the end the session shuts the door on the new PC.
Then it writes its notes to `~/.local/state/yoga-door/report.txt`.
The new PC also shuts the door on its own after 24 hours.

You can give the main PC an access that lasts.
Then you type a line on the new PC one time only.
Run this line on the main PC while the door is open.

```bash
python3 setup/yoga_keep.py elitebook
```

- After that `ssh elitebook` works from the main PC, also when the door is shut.
- The access has its own key in `~/.ssh/pc-elitebook`.
- It works from your home network only.
- It gives your user `sudo` with no password for good.
- So a person who gets into your user on the main PC also gets into that PC.
- When that PC gets a new address, change `HostName` in `~/.ssh/config`.
- `sudo /var/lib/main-pc-access/undo.sh` on that PC ends the access.

The new PC makes the first call through plain `http`.
So you use the door on your home network only.
The main PC may use `nftables` to block each call from your home network.
Then the door adds one rule to `nftables`.
The rule lets your home network reach the port of the door.
The door takes the rule out when it shuts.

- `python3 setup/yoga_door.py status` prints the state of the door.
- `python3 setup/yoga_door.py reset` makes a new code and a new key.
- `bin/install_yoga_door.sh --remove` takes the door off the main PC.
- `sudo /var/lib/yoga-door/undo.sh` shuts the door on the new PC, and an access that lasts stays.
