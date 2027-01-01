class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.80"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.80/agent-garrett-v1.1.80-macos-arm64.zip"
      sha256 "ced217b8a84a9467f8b744de4a3c316b49f33bb63fc154a67fcf6eab77223dcf"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.80/agent-garrett-v1.1.80-macos-x86_64.zip"
      sha256 "1b2f66ea1153a01c4206322b017fc580f81b3d79aa71ae120da850f48ca14839"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.80/agent-garrett-1.1.80-linux-arm64.tar.gz"
      sha256 "8cfc9842974521daa002254fb1816bd2e6b3c390b3604fbb2db2d7080b1df21f"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.80/agent-garrett-1.1.80-linux-x86_64.tar.gz"
      sha256 "18a5452285a0b53f22065f65004adfa0d8a7ac363bde941c396182a83de14135"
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
