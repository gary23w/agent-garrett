class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.63"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.63/agent-garrett-v1.1.63-macos-arm64.zip"
      sha256 "082197a9d87eee2c87f15112eabe5f31300766c17fb007b30960ba95ede595a4"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.63/agent-garrett-v1.1.63-macos-x86_64.zip"
      sha256 "84d5031d16f04f24d366975577c845f712f5714bd146de23e488ae5006090f47"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.63/agent-garrett-1.1.63-linux-arm64.tar.gz"
      sha256 "f5144f8c5a286979f9d0509e55ba8ea77680f159f86d2a893413ba893a3e6005"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.63/agent-garrett-1.1.63-linux-x86_64.tar.gz"
      sha256 "52108dce04d34ced03309782933a0c977eb5c849590d9f0ced99408b9e4f3bb6"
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
