class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.67"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.67/agent-garrett-v1.1.67-macos-arm64.zip"
      sha256 "c82fe23037eb934fd46d4de9473e3fce1dfa624fba66481b97342232590ed84e"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.67/agent-garrett-v1.1.67-macos-x86_64.zip"
      sha256 "3e7596fe17fb6b0d9b53b1e84706a9f33ab2f6e3327ef2237a1d450700053359"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.67/agent-garrett-1.1.67-linux-arm64.tar.gz"
      sha256 "1dc505e7a3cec51839b01977ff22005383d2486e62fbedc3105c64d24ad86d82"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.67/agent-garrett-1.1.67-linux-x86_64.tar.gz"
      sha256 "db9456eba01490463d417d47d4a07d17781d03efbf145bfd18229f70868505c3"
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
