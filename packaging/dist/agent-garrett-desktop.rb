cask "agent-garrett-desktop" do
  version "1.1.65"
  sha256 arm:          "b457f5bcac2a1979659de338e2100053f9f0a4e778b46f87945745e262f4aabd",
         intel:        "b457f5bcac2a1979659de338e2100053f9f0a4e778b46f87945745e262f4aabd",
         arm64_linux:  "674c34ba11a6f1ccb7b9e19236486ca2dc9b2216623c11c54ab7ac0b4770f173",
         x86_64_linux: "7009407317a91d6a5208f27ff3c1e17858956fc4872629cdb79e8667e3c03da8"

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
