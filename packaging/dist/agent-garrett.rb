class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.51"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-v1.1.51-macos-arm64.zip"
      sha256 "aa5453164ae2de81230011a1554db8126ffbad643bbd249c88a99dfdde61a49b"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-v1.1.51-macos-x86_64.zip"
      sha256 "4bace549f5075b6ed1d0df5be82e7a7e1fc8ea8887e612defab8b43cb5838484"
    end
  end

  depends_on macos: :ventura

  def install
    libexec.install "garrett", "bin", "LICENSE"
    chmod 0755, libexec/"garrett"
    chmod 0755, libexec/"bin/neuron"
    (bin/"agent-garrett").write <<~SH
      #!/bin/sh
      set -eu
      export NEURON_LOOPS_DATA="${NEURON_LOOPS_DATA:-$HOME/.local/share/garrett/data}"
      if [ "$#" -eq 0 ]; then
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
