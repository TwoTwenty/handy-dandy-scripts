#!/bin/bash

# Ensure jq is installed
if ! command -v jq &> /dev/null; then
    echo "Error: 'jq' is not installed."
    exit 1
fi

# --- 1. Authentication & .env Support ---
if [ -f .env ]; then
    # Load HF_TOKEN from .env, specifically extracting that key
    HF_TOKEN=$(grep '^HF_TOKEN=' .env | cut -d '=' -f2- | tr -d '"' | tr -d "'")
fi

if [ -z "$HF_TOKEN" ]; then
    read -p "Use Hugging Face Token? (y/N): " USE_AUTH
    if [[ "$USE_AUTH" =~ ^[Yy]$ ]]; then
        read -sp "Enter HF Token: " HF_TOKEN
        echo -e "\nToken accepted for this session."
    fi
fi

if [ -n "$HF_TOKEN" ]; then
    AUTH_HEADER="Authorization: Bearer $HF_TOKEN"
    echo ">> [INFO] Using Hugging Face Token for authentication."
else
    AUTH_HEADER="X-No-Auth: true"
    echo ">> [INFO] No token found. Using public access."
fi

# --- 2. Repository Input ---
read -p "Enter Hugging Face Repo (e.g., Qwen/Qwen2.5-VL-7B-Instruct-GGUF): " REPO_ID

OWNER=$(echo "$REPO_ID" | cut -d'/' -f1)
MODEL=$(echo "$REPO_ID" | cut -d'/' -f2)
TARGET_DIR="./$OWNER/$MODEL"
mkdir -p "$TARGET_DIR"

echo "Searching $REPO_ID recursively..."

# Fetch file list with metadata
API_URL="https://huggingface.co/api/models/$REPO_ID/tree/main?recursive=true"
FILES_JSON=$(curl -s -H "$AUTH_HEADER" "$API_URL")

if ! echo "$FILES_JSON" | jq -e . >/dev/null 2>&1; then
    echo "Error: Could not fetch repository data. Check Repo ID or Token."
    exit 1
fi

# Extract GGUF data
ALL_GGUF_JSON=$(echo "$FILES_JSON" | jq -c '.[] | select(.path | endswith(".gguf"))')

if [ -z "$ALL_GGUF_JSON" ]; then
    echo "No GGUF available for this model."
    exit 1
fi

echo "Available GGUF options:"
echo "--------------------------------"
IFS=$'\n' read -rd '' -a PATH_ARRAY <<< "$(echo "$ALL_GGUF_JSON" | jq -r '.path')"
for i in "${!PATH_ARRAY[@]}"; do
    echo "$((i+1))) ${PATH_ARRAY[$i]}"
done

read -p "Select a GGUF to download (1-${#PATH_ARRAY[@]}): " CHOICE
SELECTED_PATH=${PATH_ARRAY[$((CHOICE-1))]}

# --- 3. Shard Collection Logic ---
if [[ "$SELECTED_PATH" =~ (.*)-[0-9]{5}-of-[0-9]{5}\.gguf$ ]]; then
    BASE_PATTERN="${BASH_REMATCH[1]}"
    echo "Detected sharded collection. Adding all matching parts..."
    FILES_TO_DOWNLOAD=$(echo "$ALL_GGUF_JSON" | jq -r "select(.path | contains(\"$BASE_PATTERN\")) | .path")
else
    FILES_TO_DOWNLOAD="$SELECTED_PATH"
fi

# --- 4. Download Loop ---
GGUF_DOWNLOADED_SUCCESSFULLY=false

for FILE_PATH in $FILES_TO_DOWNLOAD; do
    SAFE_NAME=$(basename "$FILE_PATH")
    LOCAL_PATH="$TARGET_DIR/$SAFE_NAME"
    REMOTE_SIZE=$(echo "$FILES_JSON" | jq -r ".[] | select(.path==\"$FILE_PATH\") | .size")
    
    echo "--- Processing: $SAFE_NAME ---"
    
    # Skip logic
    if [ -f "$LOCAL_PATH" ]; then
        LOCAL_SIZE=$(stat -c%s "$LOCAL_PATH" 2>/dev/null || stat -f%z "$LOCAL_PATH")
        if [ "$LOCAL_SIZE" -eq "$REMOTE_SIZE" ]; then
            echo ">> [SKIP] File exists and size matches."
            GGUF_DOWNLOADED_SUCCESSFULLY=true
            continue
        fi
    fi

    # Download GGUF
    DOWNLOAD_URL="https://huggingface.co/$REPO_ID/resolve/main/$FILE_PATH?download=true"
    if curl -L -H "$AUTH_HEADER" "$DOWNLOAD_URL" -o "$LOCAL_PATH"; then
        GGUF_DOWNLOADED_SUCCESSFULLY=true
    fi
done

# --- 5. Conditional MMPROJ Download ---
if [ "$GGUF_DOWNLOADED_SUCCESSFULLY" = true ]; then
    MMPROJ_FILES=$(echo "$FILES_JSON" | jq -r '.[] | select(.path | endswith(".mmproj")) | .path')
    
    if [ -n "$MMPROJ_FILES" ]; then
        echo "GGUF detected/downloaded. Checking for Vision Projectors (mmproj)..."
        for M_PATH in $MMPROJ_FILES; do
            M_NAME=$(basename "$M_PATH")
            M_LOCAL="$TARGET_DIR/$M_NAME"
            M_REMOTE_SIZE=$(echo "$FILES_JSON" | jq -r ".[] | select(.path==\"$M_PATH\") | .size")
            
            # Skip logic for mmproj
            if [ -f "$M_LOCAL" ]; then
                M_LOCAL_SIZE=$(stat -c%s "$M_LOCAL" 2>/dev/null || stat -f%z "$M_LOCAL")
                if [ "$M_LOCAL_SIZE" -eq "$M_REMOTE_SIZE" ]; then
                    echo ">> [SKIP] $M_NAME already exists."
                    continue
                fi
            fi
            
            echo "--- Downloading Vision Projector: $M_NAME ---"
            M_URL="https://huggingface.co/$REPO_ID/resolve/main/$M_PATH?download=true"
            curl -L -H "$AUTH_HEADER" "$M_URL" -o "$M_LOCAL"
        done
    fi
else
    echo ">> [INFO] GGUF download was not completed. Skipping mmproj check."
fi

echo "--------------------------------"
echo "Success! Files are in $TARGET_DIR"
