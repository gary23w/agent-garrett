cask "agent-garrett-desktop" do
  version "1.1.58"
  sha256 arm:          "364f56d0c8c1fd86ef9387c28987f2bc2b1d018493f19dc310a9e4c958631069",
         intel:        "364f56d0c8c1fd86ef9387c28987f2bc2b1d018493f19dc310a9e4c958631069",
         arm64_linux:  "ca5d4bc6c00cc11582dd6aca0e7606e77b0cb174b3d349f0c747d7279bef60eb",
         x86_64_linux: "13eae5a0915587c3509848ded19a96319d24039972cd59a0cf47797c66ad25cd"

  on_macos do
    url "https://github.com/gary23w/agent-garrett/releases/download/v#{version}/Agent-Garrett-#{version}-universal-macos.zip"
    depends_on macos: :ventura

    app "Agent Garrett.app"
  end
  on_linux do
    cpu = on_arch_conditional arm: "aarch64", intel: "x86_64"
    url "https://github.com/gary23w/agent-garrett/releases/download/v#{version}/Agent-Garrett-#{version}-#{cpu}.AppImage"

    app_image "Agent-Garrett-#{version}-#{cpu}.AppImage", target: "Agent-Garrett.AppImage"
  end

  name "Agent Garrett"
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"

  caveats <<~EOS
    Quit Agent Garrett before changing installations. This app shares the
    Homebrew formula's profile in ~/.local/share/garrett/data. Hosted AI
    requires an active plan. Apple has not notarized the Mac application.
    macOS may prevent it from opening.
  EOS
end
