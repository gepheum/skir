# Skir PHP example

Example showing how to use skir's [PHP code generator](https://skir.build/docs/php) in a project.

## Build and run the example

```shell
# Download this repository
git clone https://github.com/gepheum/skir-php-example.git

cd skir-php-example

# Install dependencies
composer install

# Run Skir-to-PHP codegen
npx skir gen
composer dump-autoload

# Run PHPStan static type checker (level 8)
vendor/bin/phpstan analyse

# Run snippets
php snippets.php
```

### Start a SkirRPC service

From one process, run:
```shell
php -S localhost:8787 start_service.php
```

From another process, run:
```shell
php call_service.php
```
