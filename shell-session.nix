# Test the installed editor, not a checkout. Only the test driver starts
# machines. All editor input and assertions live in the Scheme suite.
{ pkgs, techne }:
let
  keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
  user = { isNormalUser = true; createHome = true; };
  suite = "${techne}/share/techne/lisp/tests/terminal/shell-session.scm";
in pkgs.testers.runNixOSTest {
  name = "techne-shell-session";
  nodes.server = {
    services.openssh.enable = true;
    users.users.tester = user // {
      openssh.authorizedKeys.keys = [ keys.snakeOilEd25519PublicKey ];
    };
    programs.bash.promptInit = ''PS1="REMOTE-READY> "'';
    environment.systemPackages = [ pkgs.hello pkgs.eza (pkgs.writeShellScriptBin "check-tty" ''
      test -t 0 && test -t 1 && test "$PWD" = /home/tester/fixture && cat /tmp/techne-side
    '') ];
  };
  nodes.client = {
    virtualisation.memorySize = 2048;
    users.users.tester = user;
    boot.kernelModules = [ "fuse" ];
    programs.fuse.enable = true;
    environment.systemPackages = with pkgs; [ fish zsh starship zoxide sshfs util-linux git eza ];
    programs.ssh.extraConfig = ''
      Host server
        User tester
        IdentityFile /home/tester/id_test
        StrictHostKeyChecking accept-new
    '';
  };
  testScript = ''
    start_all()
    server.wait_for_unit("sshd.service")
    client.wait_for_unit("multi-user.target")
    server.succeed("echo server > /tmp/techne-side; install -d -o tester /home/tester/fixture; echo stream-active > /home/tester/stream")
    client.succeed("echo client > /tmp/techne-side")
    server.succeed("mkdir /home/tester/icons && touch /home/tester/icons/main.rs")
    server.succeed("cd /home/tester/fixture && printf 'B\\nA\\n' > 'two words' && ln -s ${pkgs.hello}/bin/hello .profile && ln -s ../missing broken")
    client.succeed("install -o tester -m 600 ${keys.snakeOilEd25519PrivateKey} /home/tester/id_test")
    client.wait_until_succeeds("su - tester -c 'ssh -o BatchMode=yes server true'")
    report = client.succeed("su - tester -c 'TECHNE_SHELL_VM=1 ${techne}/bin/techne test ${suite} -k remote --timeout 200'", timeout=240)
    print(report)
    assert "3 passed, 0 failed, 0 skipped" in report
  '';
}
