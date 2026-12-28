cask "agent-garrett-desktop" do
  version "1.1.76"
  sha256 arm:          "2d98d3f4bb93f8e84d74b74d783b3c6ce8e5ecf8530955d3f48b9048bd28e3c5",
         intel:        "2d98d3f4bb93f8e84d74b74d783b3c6ce8e5ecf8530955d3f48b9048bd28e3c5",
         arm64_linux:  "14abf91c55297304e8b32c6910c80b7e55e9f31f5cde99dd83fcfafb079d9b24",
         x86_64_linux: "ec4c33f3cc4e9643a91cfd411e10775882a84f91228a54c9c394e334d7b66cae"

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
