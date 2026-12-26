# Game closes right away? Steam starts and launch arguments

Two settings fix most “it opens then closes” cases for Steam games. Change one, then play again.

## 1. Open the game’s page

Tapping a cover **starts** the game. To change its settings, **touch and hold** the cover and tap **Game Page**.

<img src="clips/g03-1.webp" width="300" alt="Game closes right away? Steam starts and launch arguments, step 1: Open the game’s page">

## 2. Steam starts

Game page › **Steam**. Default is **Steam’s choice**. If a launcher closes Madeira when it starts the game, pick the game’s own program (the game .exe) instead. Steam still starts the game and checks ownership.

<img src="clips/g03-2.webp" width="300" alt="Game closes right away? Steam starts and launch arguments, step 2: Steam starts">

## 3. Launch arguments

Launch moved: it is now **Game page › Advanced › Launch**. Its **Launch arguments** box is passed on every start; for Steam games Steam adds them to the launch option it picked. Type options exactly as the game expects.

<img src="clips/g03-3.webp" width="300" alt="Game closes right away? Steam starts and launch arguments, step 3: Launch arguments">

## 4. Per-game config line

Game page › **Advanced › This game’s config** holds lines only for this game and overrides the global file. Nothing there is needed for the first two fixes.

<img src="clips/g03-4.webp" width="300" alt="Game closes right away? Steam starts and launch arguments, step 4: Per-game config line">

## If it does not work

**Closes as soon as it starts**  
Set Steam starts to the game’s own program. Pick Steam’s choice again to undo.

**Wrong program in the list**  
The list shows programs in the game’s folder. If the right one is missing, use Repair installed files on the game’s Steam page, or Get Help (Guide 7).

**Arguments do nothing**  
Check spelling and quotes against what the game or Steam documents. Clear the box to go back to the default.

**Still stuck**  
Look at the game’s **Fixes** page first (Guide 5): new fixes for that game show there as switches. Then Get Help (Guide 7).

---
The clips are the real app screens (Madeira 0.3.6) on a simulated iPhone, with example games. [All guides](README.md)
