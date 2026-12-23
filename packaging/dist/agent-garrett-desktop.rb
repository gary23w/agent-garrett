cask "agent-garrett-desktop" do
  version "1.1.67"
  sha256 arm:          "6a2299271acc8cd7fe6789889d954c545c54650a3a689edc7f32860cff9617e8",
         intel:        "6a2299271acc8cd7fe6789889d954c545c54650a3a689edc7f32860cff9617e8",
         arm64_linux:  "9d52f0117c2b75e1955fb8f050547b95c3a397522d5e58d6163a628bdfaa99d3",
         x86_64_linux: "2234ec3757683df275f7e026c948f2fe53e3192c958d9302236e85daffd497b4"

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
