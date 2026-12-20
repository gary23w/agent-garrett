cask "agent-garrett-desktop" do
  version "1.1.64"
  sha256 arm:          "f48535e3e553a384114998c70c2c51e05cb99269238cf605d0e9aefa98464919",
         intel:        "f48535e3e553a384114998c70c2c51e05cb99269238cf605d0e9aefa98464919",
         arm64_linux:  "2d364e65b5d4fde6bd3ec336a706066e232ad6ae398ad39a9a6e011aabb63b3d",
         x86_64_linux: "bf407b9a29c604f47665d0cbf9714ad42b0a81a47ca70619f7a79b185d888bb0"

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
