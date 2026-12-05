# Skir Roc example

Example showing how to use skir's [Roc code generator](https://skir.build/docs/roc) in a project (targeting Roc 0.1.0).

## Build and run the example

```shell
# Download this repository
git clone https://github.com/gepheum/skir-roc-example.git

cd skir-roc-example

# Run Skir-to-Roc codegen
npx skir gen

# Typecheck and run snippets
roc check snippets.roc
roc snippets.roc
```

### Start a SkirRPC service

From one process, run:
```shell
roc start_service.roc
```

From another process, run:
```shell
roc call_service.roc
```
