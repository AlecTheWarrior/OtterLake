# GitHub Upload

Create a GitHub repository named `OtterLake`.

```bash
git init
git add .
git commit -m "Initial OtterLake v0.1.0"
git branch -M main
git remote add origin https://github.com/YOUR_USERNAME/OtterLake.git
git push -u origin main
```

After pushing, GitHub Actions can publish the image to GitHub Container Registry.

Package name:

```text
ghcr.io/YOUR_USERNAME/otterlake:0.1.0
```

Do not commit your real `.env` file.
