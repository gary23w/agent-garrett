cask "agent-garrett-desktop" do
  version "1.1.57"
  sha256 arm:          "c07aba597d68daae77523ce77c0b1f8a149d14324f067d9bc2b5b4f274fd0c0e",
         intel:        "c07aba597d68daae77523ce77c0b1f8a149d14324f067d9bc2b5b4f274fd0c0e",
         arm64_linux:  "9075f8ca4f8a91cb8dcca21d7d0bb9b9eec64ca617df4ff4f20c3e502a81eda2",
         x86_64_linux: "0517c0207bdd76a626f6bdf4abbc555daa78ae2f4325ca044a94a299e6d96987"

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
