class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.60"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.60/agent-garrett-v1.1.60-macos-arm64.zip"
      sha256 "5d551f51991fba85df4e92e932bcc5b899e5c828248b8a88b96245bb7342649a"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.60/agent-garrett-v1.1.60-macos-x86_64.zip"
      sha256 "3c279f981168ed62dba7f315d4eb32736c89608cc88a391a3363cdd81a691589"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.60/agent-garrett-1.1.60-linux-arm64.tar.gz"
      sha256 "4a842402abfb24bd73f1c99a6e48ddd363891a26294e5bde495b49b7be4bd1cd"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.60/agent-garrett-1.1.60-linux-x86_64.tar.gz"
      sha256 "11583825037ba9927976551e4e6b216de08432dd2946e18873c7e7b495773ee2"
    end
  end

  def install
    if OS.linux?
      libexec.install "lib/agent-garrett/garrett", "lib/agent-garrett/bin", "lib/agent-garrett/LICENSE"
    else
      libexec.install "garrett", "bin", "LICENSE"
    end
    chmod 0755, libexec/"garrett"
    chmod 0755, libexec/"bin/neuron"
    (bin/"agent-garrett").write <<~SH
      #!/bin/sh
      set -eu
      export NEURON_LOOPS_DATA="${NEURON_LOOPS_DATA:-$HOME/.local/share/garrett/data}"
      case "$NEURON_LOOPS_DATA" in
        /*) ;;
        *) NEURON_LOOPS_DATA="$PWD/$NEURON_LOOPS_DATA" ;;
      esac
      if [ "$#" -eq 0 ] || [ "$1" = --desk ] || [ "$1" = --server-only ]; then
        (umask 077 && mkdir -p "$NEURON_LOOPS_DATA")
        cd "$NEURON_LOOPS_DATA/.."
      fi
      exec "#{libexec}/garrett" "$@"
    SH
  end

  def caveats
    <<~EOS
      Run agent-garrett to open the desktop app. Hosted AI requires an active Agent Garrett plan.
      The default user profile stays in ~/.local/share/garrett/data across Homebrew upgrades.
    EOS
  end

  test do
    ENV["NEURON_LOOPS_DATA"] = (testpath/"test profile").to_s
    assert_match version.to_s, shell_output("#{bin}/agent-garrett --build-version")
    assert_predicate libexec/"bin/neuron", :executable?
    refute_path_exists libexec/"veil-install.txt"
  end
end
