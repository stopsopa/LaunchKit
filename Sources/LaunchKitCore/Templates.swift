public enum Templates {
    public static let config = """
    # LaunchKit config: the single source of truth. Plists are generated from this file.
    #
    #   PascalCase keys  = launchd plist keys, copied 1:1 (see `man launchd.plist`)
    #   lowercase keys   = LaunchKit's own: domain, enabled, description
    #   ~/               = expanded to your home in every string value
    #
    # After editing: launchkit sync
    version: 1

    # How "Open" shows a file (optional; also settable per service). Runs in /bin/sh with
    # $ABSOLUTE_PATH_TO_FILE, $LINE, $COLUMN and $LABEL set. Without it the default app is used.
    # open_command: code --goto "$ABSOLUTE_PATH_TO_FILE:$LINE:$COLUMN"
    services: []

    """

    public static let service = """
    domain: user          # user = on login, as you | system = on boot, as root
    enabled: true
    description: What this does and why.
    Label: com.example.my-script
    ProgramArguments:
      - /bin/bash
      - ~/bin/my-script.sh
    RunAtLoad: true
    StandardOutPath: ~/Library/Logs/my-script.log
    StandardErrorPath: ~/Library/Logs/my-script.log

    """
}
