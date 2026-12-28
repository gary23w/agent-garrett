class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.74"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.74/agent-garrett-v1.1.74-macos-arm64.zip"
      sha256 "c5629b707371a1c5504a9a91d14f0731e55ad9a236863b51162b17c5706ead19"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.74/agent-garrett-v1.1.74-macos-x86_64.zip"
      sha256 "c3f0b59cb331084e0d0c5f655a16846d9e10d20e8829b8bd9a14bed0856b5c2b"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.74/agent-garrett-1.1.74-linux-arm64.tar.gz"
      sha256 "d31e2351b0d7a31cdec177a5b141d14c1b05564bdc10ea11284a41aebc4fc128"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.74/agent-garrett-1.1.74-linux-x86_64.tar.gz"
      sha256 "6107a94ce2d60c51df197c8160ac28e2bb94c5863cd50b4528863248dfbbbefe"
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
