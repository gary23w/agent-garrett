class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.54"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.54/agent-garrett-v1.1.54-macos-arm64.zip"
      sha256 "90e29538a4b945aad16b0b552562a8ec2ec3df2d181a139515c0a277058dbe96"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.54/agent-garrett-v1.1.54-macos-x86_64.zip"
      sha256 "1608d767b237386bfb926fe58371aeea3bb20f24b7707b844b30dd301c640667"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.54/agent-garrett-1.1.54-linux-arm64.tar.gz"
      sha256 "b3f7fcdc40cd52dd8431da92710289eb1ddca36afe5083b1139521dea1985603"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.54/agent-garrett-1.1.54-linux-x86_64.tar.gz"
      sha256 "b0330fb3507790896c15c97659233fe965f24123075acee67c40944b2a596091"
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
