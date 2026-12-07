# Contributing to maglane

Thank you for helping with Maglane. This repository holds Docker Compose files, the installers, updates and release validation.
The [contributing guide](https://maglane.io/docs/contributing/) explains which
repository owns which change and what a reviewable pull request contains.

## Before you open a pull request

- Open an issue or a discussion first for larger changes, so the approach can be agreed on.
- Keep the change focused and describe the behavior before and after it.
- Run the checks for this repository and mention the results:

  ```bash
  python3 -m unittest discover -s scripts/tests -v
  docker compose --env-file .env.example -f docker-compose.yml -f docker-compose.production.yml config --quiet
  ```

  The [testing guide](https://maglane.io/docs/contributing/testing/#distribution-and-release-work) explains what each check covers.

## License

Maglane is licensed under the GNU Affero General Public License, version 3. See [LICENSE](LICENSE).
