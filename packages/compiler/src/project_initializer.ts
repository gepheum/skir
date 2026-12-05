import * as FileSystem from "fs";
import * as Paths from "path";
import { rewritePathForRendering } from "./io.js";

export function initializeProject(rootDir: string): void {
  const skirYmlPath = Paths.join(rootDir, "skir.yml");

  // Check if skir.yml already exists
  if (FileSystem.existsSync(skirYmlPath)) {
    console.log(
      "A skir.yml file already exists in this directory. Skipping project initialization.",
    );
    return;
  }

  // Create skir.yml file
  FileSystem.writeFileSync(skirYmlPath, SKIR_YML_CONTENT, "utf-8");

  // Check if skir-src directory exists
  const skirSrcDir = Paths.join(rootDir, "skir-src");
  if (!FileSystem.existsSync(skirSrcDir)) {
    // Create skir-src directory
    FileSystem.mkdirSync(skirSrcDir, { recursive: true });

    // Create hello_world.skir file
    const helloWorldPath = Paths.join(skirSrcDir, "hello_world.skir");
    FileSystem.writeFileSync(helloWorldPath, HELLO_WORLD_SKIR_CONTENT, "utf-8");
  }

  // Update .gitignore if it exists
  const gitIgnorePath = Paths.join(rootDir, ".gitignore");
  if (FileSystem.existsSync(gitIgnorePath)) {
    const content = FileSystem.readFileSync(gitIgnorePath, "utf-8");
    const lines = content.split(/\r?\n/);
    const toAdd: string[] = [];

    for (const dirName of ["skirout", "skir-external"]) {
      const hasDir = lines.some(
        (line) => line.trim().replace(/\/$/, "") === dirName,
      );
      if (!hasDir) {
        toAdd.push(`${dirName}/`);
      }
    }

    if (toAdd.length > 0) {
      const append = `\n${toAdd.join("\n")}\n`;
      FileSystem.appendFileSync(gitIgnorePath, append, "utf-8");
    }
  }

  console.log(`Done. Please edit: ${rewritePathForRendering(skirYmlPath)}`);
  console.log("To generate code, run: npx skir gen [--watch]");
}

const SKIR_YML_CONTENT = `# Configuration file for Skir code generator
#
# Documentation: https://skir.build/
#
# Cheat sheet:
#   npx skir gen          Generate code from .skir files
#   npx skir gen --watch  Watch for changes and regenerate automatically
#   npx skir format       Format all .skir files
#   npx skir snapshot     Take a snapshot of the source directory, verify no
#                         breaking changes since last snapshot

# Uncomment and configure the generators for your target language(s).
generators:
  # --------------------------------------------------------------------------
  # C++ code generator
  # Home: https://skir.build/docs/cpp
  # To install runtime dependencies, follow instructions in documentation
  # --------------------------------------------------------------------------
  - mod: skir-cc-gen
    outDir: ./skirout
    config:
      # Set to true if you use GoogleTest
      writeGoogleTestHeaders: false

  # # --------------------------------------------------------------------------
  # # C# code generator
  # # Home: https://skir.build/docs/csharp
  # # To install runtime dependencies: dotnet add package skir_client
  # # --------------------------------------------------------------------------
  # - mod: skir-csharp-gen
  #   outDir: ./skirout
  #   config: {}

  # # --------------------------------------------------------------------------
  # # Dart code generator
  # # Home: https://skir.build/docs/dart
  # # To install runtime dependencies: dart pub add skir_client
  # # --------------------------------------------------------------------------
  # - mod: skir-dart-gen
  #   outDir: ./lib/skirout
  #   config: {}

  # # --------------------------------------------------------------------------
  # # Elixir code generator (Community)
  # # Home: https://github.com/mishmish-dev/skir-elixir-gen
  # # Add {:skir_elixir_client, "<version spec>"} to your mix.exs dependencies
  # # --------------------------------------------------------------------------
  # - mod: skir-elixir-gen
  #   outDir: ./lib/skirout
  #   config:
  #     namespace: MyApp.Protocol

  # # --------------------------------------------------------------------------
  # # F# code generator
  # # Home: https://skir.build/docs/fsharp
  # # Complete these 2 steps:
  # # (1) Install runtime dependencies: dotnet add package skir_client
  # # (2) Add <Compile Include="skirout/Skirout.fs" /> to your .fsproj file
  # # --------------------------------------------------------------------------
  # - mod: skir-fsharp-gen
  #   outDir: ./skirout
  #   config: {}

  # # --------------------------------------------------------------------------
  # # Gleam code generator
  # # Home: https://skir.build/docs/gleam
  # # To install runtime dependencies: gleam add skir_client
  # # --------------------------------------------------------------------------
  # - mod: skir-gleam-gen
  #   outDir: ./src/skirout
  #   config: {}
  #   # Alternatively:
  #   # outDir: ./src/generated/skirout
  #   # config:
  #   #   importPathToSkirout: generated/skirout

  # # --------------------------------------------------------------------------
  # # Go code generator
  # # Home: https://skir.build/docs/go
  # # To install runtime dependencies: go get github.com/gepheum/skir-go-client
  # # --------------------------------------------------------------------------
  # - mod: skir-go-gen
  #   outDir: ./skirout
  #   config:
  #     #  Must match the module name declared in your go.mod file.
  #     goModuleName: "github.com/my-org/my-project"

  # # --------------------------------------------------------------------------
  # # Java code generator
  # # Home: https://skir.build/docs/java
  # # Add the following line to your build.gradle dependencies:
  # #    implementation("build.skir:skir-client:latest.release")
  # # --------------------------------------------------------------------------
  # - mod: skir-java-gen
  #   outDir: ./src/main/java/skirout
  #   config: {}
  #   # Alternatively:
  #   # outDir: ./src/main/java/my/project/skirout
  #   # config:
  #   #   packagePrefix: my.project.

  # # --------------------------------------------------------------------------
  # # Kotlin code generator
  # # Home: https://skir.build/docs/kotlin
  # # Add the following line to your build.gradle dependencies:
  # #   implementation("build.skir:skir-client:latest.release")
  # # --------------------------------------------------------------------------
  # - mod: skir-kotlin-gen
  #   outDir: ./src/main/kotlin/skirout
  #   config: {}
  #   # Alternatively:
  #   # outDir: ./src/main/kotlin/my/project/skirout
  #   # config:
  #   #   packagePrefix: my.project.

  # # --------------------------------------------------------------------------
  # # MoonBit code generator
  # # Home: https://skir.build/docs/moonbit
  # # To install runtime dependencies: moon add gepheum/skir-client
  # # --------------------------------------------------------------------------
  # - mod: skir-moonbit-gen
  #   outDir: ./skirout
  #   config: {}

  # # --------------------------------------------------------------------------
  # # OCaml code generator
  # # Home: https://skir.build/docs/ocaml
  # # Add skir_client to your dune libraries stanza
  # # --------------------------------------------------------------------------
  # - mod: skir-ocaml-gen
  #   outDir: ./skirout
  #   config: {}

  # # --------------------------------------------------------------------------
  # # PHP code generator
  # # Home: https://skir.build/docs/php
  # # To install runtime dependencies: composer require gepheum/skir-client
  # # --------------------------------------------------------------------------
  # - mod: skir-php-gen
  #   outDir: ./skirout
  #   config: {}
  #   # Alternatively:
  #   # outDir: ./src/skirout
  #   # config:
  #   #   namespacePrefix: "MyApp\\\\"

  # # --------------------------------------------------------------------------
  # # Python code generator
  # # Home: https://skir.build/docs/python
  # # To install runtime dependencies: pip install skir-client
  # # --------------------------------------------------------------------------
  # - mod: skir-python-gen
  #   outDir: ./skirout
  #   config: {}
  #   # Alternatively:
  #   # outDir: ./my/project/skirout
  #   # config:
  #   #   packagePrefix: my.project.

  # # --------------------------------------------------------------------------
  # # Roc code generator
  # # Home: https://skir.build/docs/roc
  # # To install runtime dependencies, follow instructions in documentation
  # # --------------------------------------------------------------------------
  # - mod: skir-roc-gen
  #   outDir: ./skirout
  #   config: {}

  # # --------------------------------------------------------------------------
  # # Ruby code generator
  # # Home: https://skir.build/docs/ruby
  # # To install runtime dependencies: gem install skir-client
  # # --------------------------------------------------------------------------
  # - mod: skir-ruby-gen
  #   outDir: ./lib/skirout
  #   config: {}
  #   # Alternatively:
  #   # outDir: ./lib/my_app/skirout
  #   # config:
  #   #   modulePrefix: "MyApp::"

  # # --------------------------------------------------------------------------
  # # Rust code generator
  # # Home: https://skir.build/docs/rust
  # # Complete these 3 steps:
  # # (1) Install runtime dependencies: cargo add skir-client
  # # (2) In ./src/lib.rs, add this line: 'pub mod skirout;'
  # # (3) Create a new ./src/skirout.rs file with this content: 'pub mod base;'
  # # --------------------------------------------------------------------------
  # - mod: skir-rust-gen
  #   outDir: ./src/skirout
  #   config: {}

  # # --------------------------------------------------------------------------
  # # Scala code generator
  # # Home: https://skir.build/docs/scala
  # # Add the following line to your build.gradle dependencies:
  # #   implementation("build.skir:skir-client:latest.release")
  # # --------------------------------------------------------------------------
  # - mod: skir-scala-gen
  #   outDir: ./src/main/scala/skirout
  #   config: {}
  #   # Alternatively:
  #   # outDir: ./src/main/scala/my/project/skirout
  #   # config:
  #   #   packagePrefix: my.project.

  # # --------------------------------------------------------------------------
  # # Swift code generator
  # # Home: https://skir.build/docs/swift
  # # To install runtime dependencies:
  # #   swift package add-dependency \
  # #       https://github.com/gepheum/skir-swift-client --branch main
  # # --------------------------------------------------------------------------
  # - mod: skir-swift-gen
  #   outDir: ./Sources/skirout
  #   config:
  #     # Whether to generate public declarations.
  #     # If false, declarations are internal.
  #     public: false

  # # --------------------------------------------------------------------------
  # # TypeScript/JavaScript code generator
  # # Home: https://skir.build/docs/typescript
  # # To install runtime dependencies: npm i skir-client
  # # --------------------------------------------------------------------------
  # - mod: skir-typescript-gen
  #   outDir: ./skirout
  #   config:
  #     # Use ".js" for ES modules, "" for CommonJS
  #     importPathExtension: ".js"

  # # --------------------------------------------------------------------------
  # # Zig code generator
  # # Home: https://skir.build/docs/zig
  # # To install runtime dependencies: zig fetch --save https://github.com/gepheum/skir-zig-client/archive/refs/tags/\${latest_tag}.tar.gz
  # # --------------------------------------------------------------------------
  # - mod: skir-zig-gen
  #   outDir: ./src/skirout
  #   config: {}

# # --------------------------------------------------------------------------
# # External Skir dependencies hosted on GitHub
# # To use an external repository, specify the GitHub repository identifier
# # in the format "@owner/repository-name" and the release tag version.
# # --------------------------------------------------------------------------
# dependencies:
#   # Add a dependency to:
#   #   https://github.com/gepheum/skir-fantasy-game-example/tree/v1.0.0
#   "@gepheum/skir-fantasy-game-example": v1.0.0

# # --------------------------------------------------------------------------
# # GitHub Personal Access Token (required for private dependencies)
# # Set this to the name of an environment variable containing your GitHub
# # token. The token is used to authenticate when downloading dependencies.
# # --------------------------------------------------------------------------
# githubTokenEnvVar: GITHUB_TOKEN
`;

const HELLO_WORLD_SKIR_CONTENT = `/// A point in 2D space.
struct Point {
  /// x-coordinate
  x: int32;
  /// y-coordinate
  y: int32;
}
`;
