cask "agent-garrett-desktop" do
  version "1.1.61"
  sha256 arm:          "d962bd060e4f2dd3ea2e8d61437169ae8ca28e79d74bdb80f5d7d1b6282c1e04",
         intel:        "d962bd060e4f2dd3ea2e8d61437169ae8ca28e79d74bdb80f5d7d1b6282c1e04",
         arm64_linux:  "dc0e58c5a898cf319f782701d8d38a81ee1fad55f3da5510c88f8ff91198df32",
         x86_64_linux: "b3add4dd01dd0479730bfd4eccd10c237c19de9bdf57affd9aeb1f23fb9e37ea"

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
