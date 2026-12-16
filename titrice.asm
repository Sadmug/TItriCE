; ============================================================================
; TITRICE for TI-82 Advanced Edition Python / TI-83 PCE / TI-84+ CE (eZ80 ADL)
; Real-time 60 FPS, 320x240 16-bit RGB565 direct VRAM, hardware matrix keypad
; Features: Xorshift32 + HW Timer/RTC/Menu Entropy RNG, Hold, Pause, Main Menu
; Zero OS ROM call dependencies - zero wild reads/writes
; ============================================================================

USER_MEM        EQU 0D1A881h
VRAM_ADDR       EQU 0D40000h
VRAM_BYTES_M2   EQU 0257FEh         ; 320*240*2 - 2 = 153598

; PL111 LCD Controller MMIO
LCD_RIS         EQU 0E30020h        ; Raw Interrupt Status (bit 2 = LNBU VSync)
LCD_ICR         EQU 0E30028h        ; Interrupt Clear Register

; Timers & RTC MMIO (read-only entropy sources)
TMR1_CNT        EQU 0F20000h        ; Hardware Timer 1 counter
TMR2_CNT        EQU 0F20010h        ; Hardware Timer 2 counter
TMR3_CNT        EQU 0F20020h        ; Hardware Timer 3 (32.768 kHz OS counter)
RTC_SEC         EQU 0F80000h        ; Hardware RTC Seconds
RTC_MIN         EQU 0F80004h        ; Hardware RTC Minutes

; Keypad Controller MMIO
KB_CONFIG       EQU 0F50000h        ; Scan mode register (3 = MODE_3_CONTINUOUS)
KB_G1           EQU 0F50012h        ; [2nd]=0x20, [Mode]=0x40
KB_G2           EQU 0F50014h        ; [Math]=0x40, [Alpha]=0x80
KB_G3           EQU 0F50016h        ; [0]=0x01, [4]=0x04, [7]=0x08
KB_G4           EQU 0F50018h        ; [2]=0x02, [5]=0x04, [8]=0x08
KB_G5           EQU 0F5001Ah        ; [6]=0x04, [9]=0x08
KB_G6           EQU 0F5001Ch        ; [Entrer]=0x01, [Annul/Clear]=0x40
KB_G7           EQU 0F5001Eh        ; [Down]=0x01, [Left]=0x02, [Right]=0x04, [Up]=0x08

; RGB565 Palette Constants
COL_BG          EQU 010A4h          ; Midnight slate background
COL_PANEL       EQU 018E5h          ; HUD card fill
COL_WELL        EQU 00842h          ; Playfield dark navy
COL_DOT         EQU 031C9h          ; Subtle well grid dot
COL_BORDER      EQU 08CD7h          ; Steel frame border
COL_WHITE       EQU 0FFFFh
COL_GOLD        EQU 0FEA4h
COL_GRAY        EQU 0ADB9h
COL_BANNER_BG   EQU 02084h
COL_RED_ALERT   EQU 0F986h
COL_CYAN_ACC    EQU 006FFh

; Playfield layout (10x20 cells, 11x11 px per cell -> 110x220 px)
WELL_X          EQU 105
WELL_Y          EQU 10

    ORG 0D1A87Fh
    DB 0EFh, 07Bh                   ; tExtTok, tAsm84CeCmp -> entry at 0xD1A881

entry_point:
    di
    push iy

    ; Save TI-OS keypad scan configuration & enable MODE_3_CONTINUOUS
    ld a, (KB_CONFIG)
    ld (saved_kb_cfg), a
    or a, 3
    ld (KB_CONFIG), a

    ; Initial hardware entropy gather at boot
    call mix_hw_entropy

    ; Wait until launch key is released & flush initial key edges
    call wait_all_keys_up
    call poll_keys
    call poll_keys

; ============================================================================
; Main Menu Overlay ("PLAY", "LEVEL: < XX >", "CONTROLS", "LEAVE")
; ============================================================================
show_main_menu:
    ; Reset preview board/HUD state so clean game chrome renders behind modal
    call clear_board_and_stats
    call draw_static_ui
    call draw_hold_box
    call draw_hud
    call draw_empty_well

    xor a, a
    ld (menu_sel), a
    call draw_menu_modal

menu_loop:
    call wait_vsync
    call poll_keys

    ; [Annul/Clear] on Main Menu exits straight to OS
    ld a, (edge_g6)
    and a, 040h
    jp nz, exit_to_os

    ; Left ([Left] G7 bit 1 or [4] G3 bit 2) -> decrease starting speed level (1..15)
    ld a, (edge_g7)
    and a, 002h
    jr nz, menu_lvl_dec
    ld a, (edge_g3)
    and a, 004h
    jr z, menu_chk_right
menu_lvl_dec:
    ld a, (start_level)
    dec a
    jr nz, menu_set_lvl
    ld a, 15
    jr menu_set_lvl

menu_chk_right:
    ; Right ([Right] G7 bit 2 or [6] G5 bit 2) -> increase starting speed level (1..15)
    ld a, (edge_g7)
    and a, 004h
    jr nz, menu_lvl_inc
    ld a, (edge_g5)
    and a, 004h
    jr z, menu_chk_up
menu_lvl_inc:
    ld a, (start_level)
    inc a
    cp a, 16
    jr c, menu_set_lvl
    ld a, 1
menu_set_lvl:
    ld (start_level), a
    ld (cur_level), a
    call draw_hud
    call draw_menu_modal
    jr menu_loop

menu_chk_up:
    ; Up ([Up] in G7 bit 3) -> menu_sel = (menu_sel + 3) mod 4
    ld a, (edge_g7)
    and a, 008h
    jr z, menu_chk_down
    ld a, (menu_sel)
    or a, a
    jr nz, menu_dec_sel
    ld a, 4
menu_dec_sel:
    dec a
    ld (menu_sel), a
    call draw_menu_items
    jp menu_loop

menu_chk_down:
    ; Down ([Down] in G7 bit 0, or [2] in G4 bit 1)
    ld a, (edge_g7)
    and a, 001h
    jr nz, menu_inc_sel
    ld a, (edge_g4)
    and a, 002h
    jr z, menu_chk_select
menu_inc_sel:
    ld a, (menu_sel)
    inc a
    cp a, 4
    jr c, menu_store_down
    xor a, a
menu_store_down:
    ld (menu_sel), a
    call draw_menu_items
    jp menu_loop

menu_chk_select:
    ; Confirm ([Entrer] G6 bit 0, [2nd] G1 bit 5, or [5] G4 bit 2)
    ld a, (edge_g6)
    and a, 001h
    jr nz, menu_activate
    ld a, (edge_g1)
    and a, 020h
    jr nz, menu_activate
    ld a, (edge_g4)
    and a, 004h
    jp z, menu_loop

menu_activate:
    ld a, (menu_sel)
    or a, a
    jr z, start_new_game            ; 0 = PLAY
    cp a, 1
    jp z, menu_lvl_inc              ; 1 = LEVEL: cycle 01..15
    cp a, 2
    jp nz, exit_to_os               ; 3 = LEAVE

    ; 2 = CONTROLS modal overlay
    call draw_controls_modal
ctrl_wait_loop:
    call wait_vsync
    call poll_keys
    ; Return to Main Menu on [Entrer], [2nd], [5], or [Annul]
    ld a, (edge_g6)
    and a, 041h
    jr nz, ctrl_close
    ld a, (edge_g1)
    and a, 020h
    jr nz, ctrl_close
    ld a, (edge_g4)
    and a, 004h
    jr z, ctrl_wait_loop
ctrl_close:
    call draw_static_ui
    call draw_hold_box
    call draw_hud
    call draw_empty_well
    call draw_menu_modal
    jp menu_loop

; ============================================================================
; Start Gameplay & 60 FPS Real-Time Loop
; ============================================================================
start_new_game:
    ; Latch human reaction spin-counter + hardware timers/RTC into Xorshift32!
    call mix_hw_entropy
    call init_game
    call draw_static_ui
    call draw_hold_box
    call draw_hud
    call update_ghost
    call draw_well

main_loop:
    call wait_vsync

    ld hl, (frame_cnt)
    inc hl
    ld (frame_cnt), hl

    call poll_keys

    ; ---- Quit: [Annul/Clear] ONLY (G6 bit 6) ----
    ld a, (edge_g6)
    and a, 040h
    jp nz, exit_to_os

    ; ---- Pause: [Math] (G2 bit 6) or [0] (G3 bit 0) ----
    ld a, (edge_g2)
    and a, 040h
    jp nz, do_pause
    ld a, (edge_g3)
    and a, 001h
    jp nz, do_pause

    xor a, a
    ld (dirty_well), a

    ; ---- HOLD: [Mode] (G1 bit 6) or [8] (G4 bit 3) ----
    ld a, (edge_g1)
    and a, 040h
    jr nz, do_hold
    ld a, (edge_g4)
    and a, 008h
    jr z, after_hold
do_hold:
    call try_hold
    ld a, (game_over)
    or a, a
    jp nz, handle_game_over
after_hold:

    ; ---- Horizontal movement with DAS (12 frames) / ARR (3 frames) ----
    ld b, 0                         ; B = desired dir: -1 (0xFF), 0, +1
    ld a, (cur_g7)
    and a, 002h
    jr nz, want_left
    ld a, (cur_g3)
    and a, 004h
    jr z, chk_right_held
want_left:
    ld b, 0FFh
    jr got_horiz_dir
chk_right_held:
    ld a, (cur_g7)
    and a, 004h
    jr nz, want_right
    ld a, (cur_g5)
    and a, 004h
    jr z, got_horiz_dir
want_right:
    ld b, 1
got_horiz_dir:
    ld a, b
    or a, a
    jr nz, horiz_active
    xor a, a
    ld (das_dir), a
    ld (das_timer), a
    jr after_horiz

horiz_active:
    ld hl, das_dir
    cp a, (hl)
    jr z, horiz_same_dir
    ld (hl), a
    ld a, 12
    ld (das_timer), a
    ld a, b
    call try_move_x
    jr after_horiz

horiz_same_dir:
    ld a, (das_timer)
    dec a
    ld (das_timer), a
    jr nz, after_horiz
    ld a, 3
    ld (das_timer), a
    ld a, b
    call try_move_x

after_horiz:
    ; ---- Rotation (edge-triggered) ----
    ; Clockwise: [2nd] (G1 bit 5) or [9] (G5 bit 3)
    ld a, (edge_g1)
    and a, 020h
    jr nz, do_rot_cw
    ld a, (edge_g5)
    and a, 008h
    jr z, chk_rot_ccw
do_rot_cw:
    ld a, 1
    call try_rotate
    jr after_rot

chk_rot_ccw:
    ; Counter-clockwise: [Alpha] (G2 bit 7) or [7] (G3 bit 3)
    ld a, (edge_g2)
    and a, 080h
    jr nz, do_rot_ccw
    ld a, (edge_g3)
    and a, 008h
    jr z, after_rot
do_rot_ccw:
    ld a, 0FFh
    call try_rotate

after_rot:
    ; ---- Hard Drop (edge-triggered): [Up] (G7 bit 3), [5] (G4 bit 2), or [Entrer] (G6 bit 0) ----
    ld a, (edge_g7)
    and a, 008h
    jr nz, do_hard_drop
    ld a, (edge_g4)
    and a, 004h
    jr nz, do_hard_drop
    ld a, (edge_g6)
    and a, 001h
    jr z, chk_gravity_step
do_hard_drop:
    call hard_drop_and_lock
    ld a, (game_over)
    or a, a
    jp nz, handle_game_over
    call draw_well
    jp main_loop

chk_gravity_step:
    ; ---- Soft Drop & Automatic Level Gravity ----
    ld c, 0
    ld a, (cur_g7)
    and a, 001h
    jr nz, soft_held
    ld a, (cur_g4)
    and a, 002h
    jr z, calc_grav_speed
soft_held:
    ld c, 1
calc_grav_speed:
    ld a, c
    or a, a
    jr z, use_level_grav
    ld b, 1                         ; Soft drop = 1 frame/row (60 rows/sec zip)
    jr check_grav_timer
use_level_grav:
    ld a, (cur_level)
    dec a
    cp a, 20
    jr c, lv_idx_ok
    ld a, 19
lv_idx_ok:
    ld hl, grav_table
    ld de, 0
    ld e, a
    add hl, de
    ld b, (hl)

check_grav_timer:
    ld a, (grav_timer)
    inc a
    ld (grav_timer), a
    cp a, b
    jr c, check_floor_lock

    xor a, a
    ld (grav_timer), a

    ld a, (piece_type)
    ld d, a
    ld a, (piece_rot)
    ld e, a
    ld a, (piece_x)
    ld b, a
    ld a, (piece_y)
    inc a
    push bc
    ld c, a
    call check_collision
    pop bc
    jr nz, touching_floor

    ld a, (piece_y)
    inc a
    ld (piece_y), a
    xor a, a
    ld (lock_timer), a
    ld a, 1
    ld (dirty_well), a
    ld a, c
    or a, a
    jr z, check_render
    ld de, 1
    call add_score
    call draw_hud
    jr check_render

touching_floor:
check_floor_lock:
    ld a, (piece_type)
    ld d, a
    ld a, (piece_rot)
    ld e, a
    ld a, (piece_x)
    ld b, a
    ld a, (piece_y)
    inc a
    ld c, a
    call check_collision
    jr z, not_on_floor

    ld b, 20
    ld a, (cur_level)
    cp a, 14
    jr c, cfl_got_max
    ld b, 16
    cp a, 17
    jr c, cfl_got_max
    ld b, 12
cfl_got_max:
    ld a, (lock_timer)
    inc a
    ld (lock_timer), a
    cp a, b
    jr c, check_render

    call lock_and_spawn
    ld a, (game_over)
    or a, a
    jp nz, handle_game_over
    jr check_render

not_on_floor:
    xor a, a
    ld (lock_timer), a

check_render:
    ld a, (dirty_well)
    or a, a
    jp z, main_loop
    call update_ghost
    call draw_well
    jp main_loop

; ============================================================================
; Pause Overlay ([Math] or [0]) - Hides Stack & Freezes Timers
; ============================================================================
do_pause:
    ; Reset DAS so held horizontal keys don't auto-lurch on unpause
    xor a, a
    ld (das_dir), a
    ld (das_timer), a

    ; Blank playfield behind pause modal (anti-pause-buffering)
    call draw_empty_well

    ld a, 80
    ld b, 78
    ld de, COL_CYAN_ACC
    call draw_modal_frame
    ld hl, tbl_pause_txt
    call draw_text_table

pause_wait_loop:
    call wait_vsync
    call poll_keys
    ; [Annul/Clear] -> Quit cleanly
    ld a, (edge_g6)
    and a, 040h
    jp nz, exit_to_os
    ; [Math] (G2 bit 6), [0] (G3 bit 0), or [Entrer] (G6 bit 0) -> Resume!
    ld a, (edge_g2)
    and a, 040h
    jr nz, resume_from_pause
    ld a, (edge_g3)
    and a, 001h
    jr nz, resume_from_pause
    ld a, (edge_g6)
    and a, 001h
    jr z, pause_wait_loop

resume_from_pause:
    ; Repaint overlapped HUD edges + Hold + Stats + Playfield cleanly
    call draw_static_ui
    call draw_hold_box
    call draw_hud
    call draw_well
    jp main_loop

; ============================================================================
; Game Over Modal & Replay / Quit Loop
; ============================================================================
handle_game_over:
    call draw_well
    ld a, 80
    ld b, 78
    ld de, COL_RED_ALERT
    call draw_modal_frame
    ld hl, tbl_gameover_txt
    call draw_text_table

go_wait_loop:
    call wait_vsync
    call poll_keys
    ; [Entrer], [2nd], or [5] -> Play Again (re-mixes menu/reaction entropy!)
    ld a, (edge_g6)
    and a, 001h
    jp nz, start_new_game
    ld a, (edge_g1)
    and a, 020h
    jp nz, start_new_game
    ld a, (edge_g4)
    and a, 004h
    jp nz, start_new_game
    ; [Annul/Clear] ONLY -> Quit
    ld a, (edge_g6)
    and a, 040h
    jr z, go_wait_loop

; ============================================================================
; Clean Exit to TI-OS / arTIfiCE / Cesium
; ============================================================================
exit_to_os:
    call wait_all_keys_up
    ld de, COL_WHITE
    call clear_screen
    ld a, (saved_kb_cfg)
    ld (KB_CONFIG), a
    pop iy
    ei
    ret

; ============================================================================
; True Entropy Mixer + 32-Bit Marsaglia Xorshift32 PRNG + 7-Bag Shuffler
; ============================================================================
mix_hw_entropy:
    ; Mix 4 bytes of hardware entropy into rng32[0..3]
    ld a, (rng32)
    ld hl, entropy_cnt
    xor a, (hl)
    ld hl, TMR1_CNT
    xor a, (hl)
    ld hl, RTC_SEC
    xor a, (hl)
    ld b, a
    ld a, r
    xor a, b
    ld (rng32), a

    ld a, (rng32 + 1)
    ld hl, entropy_cnt + 1
    xor a, (hl)
    ld hl, TMR2_CNT
    xor a, (hl)
    ld hl, RTC_MIN
    xor a, (hl)
    add a, 09Eh
    ld (rng32 + 1), a

    ld a, (rng32 + 2)
    ld hl, entropy_cnt + 2
    xor a, (hl)
    ld hl, TMR3_CNT
    xor a, (hl)
    ld hl, frame_cnt
    xor a, (hl)
    add a, 037h
    ld (rng32 + 2), a

    ld a, (rng32 + 3)
    ld hl, TMR1_CNT + 1
    xor a, (hl)
    ld hl, TMR3_CNT + 1
    xor a, (hl)
    ld b, a
    ld a, r
    rlca
    xor a, b
    add a, 079h
    ld (rng32 + 3), a

    ; Guarantee non-zero 32-bit state (Xorshift32 invariant)
    ld hl, rng32
    ld a, (hl)
    inc hl
    or a, (hl)
    inc hl
    or a, (hl)
    inc hl
    or a, (hl)
    jr nz, mhe_warmup
    ld a, 0F5h
    ld (rng32), a
    ld a, 079h
    ld (rng32 + 1), a
    ld a, 02Bh
    ld (rng32 + 2), a
    ld a, 06Dh
    ld (rng32 + 3), a

mhe_warmup:
    ; Warm up 8 rounds so 1-bit reaction differences avalanche across all 32 bits
    ld b, 8
mhe_wlp:
    push bc
    call rand8
    pop bc
    djnz mhe_wlp
    ret

; 32-bit Marsaglia Xorshift32:
;   x ^= x << 13
;   x ^= x >> 17
;   x ^= x << 5
; Returns uniformly mixed 8-bit value in A (preserves full 2^32 - 1 state period)
rand8:
    ; Copy rng32 -> rng_tmp and shift left 13
    call copy_rng_to_tmp
    ld b, 13
    call shl_tmp32
    call xor_tmp_into_rng

    ; Copy rng32 -> rng_tmp and shift right 17
    call copy_rng_to_tmp
    ld b, 17
    call shr_tmp32
    call xor_tmp_into_rng

    ; Copy rng32 -> rng_tmp and shift left 5
    call copy_rng_to_tmp
    ld b, 5
    call shl_tmp32
    call xor_tmp_into_rng

    ; Fold 32-bit state into output byte A
    ld a, (rng32)
    ld hl, rng32 + 1
    xor a, (hl)
    inc hl
    add a, (hl)
    inc hl
    xor a, (hl)
    ret

copy_rng_to_tmp:
    ld hl, rng32
    ld de, rng_tmp
    ld bc, 4
    ldir
    ret

xor_tmp_into_rng:
    ld hl, rng32
    ld de, rng_tmp
    ld b, 4
xtir_lp:
    ld a, (de)
    xor a, (hl)
    ld (hl), a
    inc hl
    inc de
    djnz xtir_lp
    ret

shl_tmp32:
    ld hl, rng_tmp
    sla (hl)
    inc hl
    rl (hl)
    inc hl
    rl (hl)
    inc hl
    rl (hl)
    djnz shl_tmp32
    ret

shr_tmp32:
    ld hl, rng_tmp + 3
    srl (hl)
    dec hl
    rr (hl)
    dec hl
    rr (hl)
    dec hl
    rr (hl)
    djnz shr_tmp32
    ret

; ============================================================================
; Game State Init, 7-Bag & HOLD Mechanic
; ============================================================================
clear_board_and_stats:
    ld hl, board
    ld b, 200
    xor a, a
cbs_clr:
    ld (hl), a
    inc hl
    djnz cbs_clr

    ld hl, 0
    ld (score_val), hl
    ld (lines_val), hl
    ld a, (start_level)
    ld (cur_level), a
    ld a, 0FFh
    ld (hold_type), a
    ld (next_type), a
    xor a, a
    ld (hold_used), a
    ld (game_over), a
    ld (grav_timer), a
    ld (lock_timer), a
    ld (lock_resets), a
    ld (das_dir), a
    ld (das_timer), a
    ret

init_game:
    call clear_board_and_stats
    ld a, 7
    ld (bag_idx), a
    call next_from_bag
    ld (next_type), a
    call spawn_piece
    ret

next_from_bag:
    ld a, (bag_idx)
    cp a, 7
    jr c, nfb_take
    ld hl, bag_buf
    xor a, a
nfb_fill:
    ld (hl), a
    inc hl
    inc a
    cp a, 7
    jr c, nfb_fill

    ; Fisher-Yates shuffle i = 6..1 using unbiased rejection sampling
    ld c, 6
nfb_shuf:
    ld b, c
    inc b                           ; B = i + 1 (2..7)
    ; Rejection threshold: largest multiple of B <= 256 (avoids modulo bias!)
    ; Since B <= 7, 252 (36*7) or simple 240..255 check: reject if A >= (256 - (256 mod B))
nfb_pick:
    push bc
    call rand8
    pop bc
    ; Fast unbiased range: reject A >= 252 when B=7/6/3/2, >= 255 when B=5, >= 252<=256
    cp a, 250                       ; for B in 2..7: 252,252,256,255,252,252 -> accept < 252 (or <250? wait: use exact limit table!)
    jr c, nfb_mod
    ld hl, mod_limits - 2
    ld de, 0
    ld e, b
    add hl, de
    cp a, (hl)
    jr nc, nfb_pick
nfb_mod:
    cp a, b
    jr c, nfb_mod_done
    sub a, b
    jr nfb_mod
nfb_mod_done:
    ld hl, bag_buf
    ld de, 0
    ld e, c
    add hl, de
    ex de, hl                       ; DE = &bag_buf[C]
    ld hl, bag_buf
    push bc
    ld bc, 0
    ld c, a
    add hl, bc                      ; HL = &bag_buf[A]
    pop bc
    ld a, (de)
    ld b, (hl)
    ld (hl), a
    ld a, b
    ld (de), a
    dec c
    jr nz, nfb_shuf
    xor a, a
    ld (bag_idx), a

nfb_take:
    ld hl, bag_buf
    ld de, 0
    ld e, a
    add hl, de
    inc a
    ld (bag_idx), a
    ld a, (hl)
    ret

spawn_piece:
    xor a, a
    ld (hold_used), a
spawn_from_next:
    ld a, (next_type)
    ld (piece_type), a
    call next_from_bag
    ld (next_type), a
init_active_piece_pos:
    xor a, a
    ld (piece_rot), a
    ld (grav_timer), a
    ld (lock_timer), a
    ld (lock_resets), a
    ld a, 3
    ld (piece_x), a

    ld a, (piece_type)
    ld d, a
    ld e, 0
    call get_piece_mask
    ld a, e
    and a, 00Fh
    jr nz, sp_y0
    ld a, 0FFh
    jr sp_set_y
sp_y0:
    xor a, a
sp_set_y:
    ld (piece_y), a

    ld a, (piece_type)
    ld d, a
    ld e, 0
    ld a, (piece_x)
    ld b, a
    ld a, (piece_y)
    ld c, a
    call check_collision
    jr z, sp_ok
    ld a, 1
    ld (game_over), a
sp_ok:
    ld a, 1
    ld (dirty_well), a
    ret

; HOLD current piece ([Mode] or [8]) - allowed once per locked piece
try_hold:
    ld a, (hold_used)
    or a, a
    ret nz                          ; already used Hold this turn!

    ld a, 1
    ld (hold_used), a

    ld a, (hold_type)
    cp a, 0FFh
    jr nz, th_swap

    ; First Hold of game: store piece_type -> hold_type, pull next_type
    ld a, (piece_type)
    ld (hold_type), a
    call spawn_from_next
    call draw_hold_box
    call draw_hud
    ret

th_swap:
    ; Swap piece_type <-> hold_type and reset position to top of well
    ld b, a                         ; B = old hold_type
    ld a, (piece_type)
    ld (hold_type), a
    ld a, b
    ld (piece_type), a
    call init_active_piece_pos
    call draw_hold_box
    ret

; ============================================================================
; Movement, Rotation (with Wall Kicks), Hard Drop, Locking & Line Clear
; ============================================================================
try_move_x:
    ld c, a
    ld a, (piece_x)
    add a, c
    ld b, a
    ld a, (piece_y)
    ld c, a
    ld a, (piece_type)
    ld d, a
    ld a, (piece_rot)
    ld e, a
    push bc
    call check_collision
    pop bc
    ret nz
    ld a, b
    ld (piece_x), a
    ld a, 1
    ld (dirty_well), a
    call bump_lock_delay
    ret

try_rotate:
    ld b, a
    ld a, (piece_rot)
    add a, b
    and a, 3
    ld (cand_rot), a

    ld hl, kick_offsets
    ld b, 5
tr_kick_loop:
    push bc
    push hl
    ld c, (hl)
    ld a, (piece_x)
    add a, c
    ld b, a
    ld a, (piece_y)
    ld c, a
    ld a, (piece_type)
    ld d, a
    ld a, (cand_rot)
    ld e, a
    push bc
    call check_collision
    pop bc
    pop hl
    jr z, tr_kick_ok
    inc hl
    pop bc
    djnz tr_kick_loop
    ret

tr_kick_ok:
    pop af
    ld a, b
    ld (piece_x), a
    ld a, (cand_rot)
    ld (piece_rot), a
    ld a, 1
    ld (dirty_well), a
    call bump_lock_delay
    ret

bump_lock_delay:
    ld a, (lock_timer)
    or a, a
    ret z
    ld a, (lock_resets)
    cp a, 8
    ret nc
    inc a
    ld (lock_resets), a
    xor a, a
    ld (lock_timer), a
    ret

update_ghost:
    ld a, (piece_y)
    ld (ghost_y), a
ug_loop:
    ld a, (piece_type)
    ld d, a
    ld a, (piece_rot)
    ld e, a
    ld a, (piece_x)
    ld b, a
    ld a, (ghost_y)
    inc a
    ld c, a
    call check_collision
    ret nz
    ld a, (ghost_y)
    inc a
    ld (ghost_y), a
    jr ug_loop

hard_drop_and_lock:
    ld hl, 0
hd_loop:
    push hl
    ld a, (piece_type)
    ld d, a
    ld a, (piece_rot)
    ld e, a
    ld a, (piece_x)
    ld b, a
    ld a, (piece_y)
    inc a
    ld c, a
    call check_collision
    pop hl
    jr nz, hd_landed
    ld a, (piece_y)
    inc a
    ld (piece_y), a
    inc hl
    inc hl
    jr hd_loop
hd_landed:
    ex de, hl
    call add_score
    call lock_and_spawn
    ret

lock_and_spawn:
    ld a, (piece_type)
    ld d, a
    ld a, (piece_rot)
    ld e, a
    call get_piece_mask

    ld c, 0
las_stamp:
    bit 0, e
    jr z, las_next_bit
    ld a, c
    rrca
    rrca
    and a, 3
    ld b, a
    ld a, (piece_y)
    add a, b
    bit 7, a
    jr nz, las_next_bit
    cp a, 20
    jr nc, las_next_bit
    ld h, a
    ld l, 10
    mlt hl
    ld a, c
    and a, 3
    ld b, a
    ld a, (piece_x)
    add a, b
    push de
    ld de, 0
    ld e, a
    add hl, de
    ld de, board
    add hl, de
    ld a, (piece_type)
    inc a
    ld (hl), a
    pop de

las_next_bit:
    srl d
    rr e
    inc c
    ld a, c
    cp a, 16
    jr c, las_stamp

    xor a, a
    ld (cleared_cnt), a
    ld c, 19
las_row_check:
    ld d, c
    ld e, 10
    mlt de
    ld hl, board
    add hl, de
    ld b, 10
las_col_chk:
    ld a, (hl)
    or a, a
    jr z, las_row_not_full
    inc hl
    djnz las_col_chk

    ld a, (cleared_cnt)
    inc a
    ld (cleared_cnt), a

    ld a, c
    or a, a
    jr z, las_zero_top
    ld d, c
    ld e, 10
    mlt de
    push bc
    push de
    pop bc
    ld hl, board
    add hl, de
    dec hl
    push hl
    ld de, 10
    add hl, de
    ex de, hl
    pop hl
las_shift_loop:
    ld a, (hl)
    ld (de), a
    dec hl
    dec de
    dec bc
    ld a, b
    or a, c
    jr nz, las_shift_loop
    pop bc

las_zero_top:
    ld hl, board
    ld b, 10
    xor a, a
las_zt_loop:
    ld (hl), a
    inc hl
    djnz las_zt_loop
    jr las_row_check

las_row_not_full:
    ld a, c
    or a, a
    jr z, las_scoring
    dec c
    jr las_row_check

las_scoring:
    ld a, (cleared_cnt)
    or a, a
    jr z, las_next_piece

    ld hl, (lines_val)
    ld de, 0
    ld e, a
    add hl, de
    ld (lines_val), hl

    ; Speed level = min(20, start_level + lines_val / 10)
    ld a, (start_level)
    ld b, a
    cp a, 20
    jr nc, las_lvl_cap
    ld de, 10
las_lvl_div:
    or a, a
    sbc hl, de
    jr c, las_lvl_done
    inc b
    ld a, b
    cp a, 20
    jr c, las_lvl_div
    jr las_lvl_done
las_lvl_cap:
    ld b, 20
las_lvl_done:
    ld a, b
    ld (cur_level), a

    ld a, (cleared_cnt)
    add a, a
    ld hl, line_pts_tbl
    ld de, 0
    ld e, a
    add hl, de
    ld e, (hl)
    inc hl
    ld d, (hl)
    ld hl, 0
    ld l, e
    ld h, d
    ex de, hl
    ld hl, 0
    ld a, (cur_level)
    ld b, a
las_mul_lvl:
    add hl, de
    djnz las_mul_lvl
    ex de, hl
    call add_score

las_next_piece:
    call spawn_piece
    call update_ghost
    call draw_hold_box
    call draw_hud
    ld a, 1
    ld (dirty_well), a
    ret

add_score:
    ld hl, (score_val)
    add hl, de
    ld de, 1000000
    or a, a
    sbc hl, de
    jr nc, as_cap
    add hl, de
    ld (score_val), hl
    ret
as_cap:
    ld hl, 999999
    ld (score_val), hl
    ret

; ============================================================================
; Piece Mask & Collision Helper
; ============================================================================
get_piece_mask:
    ld a, d
    add a, a
    add a, a
    add a, e
    add a, a
    ld hl, piece_masks
    ld bc, 0
    ld c, a
    add hl, bc
    ld e, (hl)
    inc hl
    ld d, (hl)
    ret

check_collision:
    push bc
    call get_piece_mask
    pop bc
    ld (cc_x), bc
    ld l, 0
cc_loop:
    bit 0, e
    jr z, cc_next
    ld a, l
    and a, 3
    ld h, a
    ld a, (cc_x + 1)
    add a, h
    bit 7, a
    jr nz, cc_hit
    cp a, 10
    jr nc, cc_hit
    ld (cc_cx), a

    ld a, l
    rrca
    rrca
    and a, 3
    ld h, a
    ld a, (cc_x)
    add a, h
    bit 7, a
    jr nz, cc_next
    cp a, 20
    jr nc, cc_hit

    push de
    push hl
    ld h, a
    ld l, 10
    mlt hl
    ld de, 0
    ld a, (cc_cx)
    ld e, a
    add hl, de
    ld de, board
    add hl, de
    ld a, (hl)
    pop hl
    pop de
    or a, a
    jr nz, cc_hit

cc_next:
    srl d
    rr e
    inc l
    ld a, l
    cp a, 16
    jr c, cc_loop
    xor a, a
    ret
cc_hit:
    ld a, 1
    or a, a
    ret

; ============================================================================
; Hardware VSync (with 48 MHz Entropy Counter) & Keypad Matrix Polling
; ============================================================================
wait_vsync:
    ld a, 4
    ld (LCD_ICR), a
    ld hl, (entropy_cnt)
    ld bc, 60000
wv_poll:
    inc hl                          ; High-frequency spin counter for human timing entropy!
    ld a, (LCD_RIS)
    and a, 4
    jr nz, wv_done
    dec bc
    ld a, b
    or a, c
    jr nz, wv_poll
wv_done:
    ld (entropy_cnt), hl
    ret

wait_all_keys_up:
    ld bc, 4000
waku_loop:
    ld a, (KB_G1)
    ld d, a
    ld a, (KB_G2)
    or a, d
    ld d, a
    ld a, (KB_G3)
    or a, d
    ld d, a
    ld a, (KB_G4)
    or a, d
    ld d, a
    ld a, (KB_G6)
    or a, d
    ld d, a
    ld a, (KB_G7)
    or a, d
    ret z
    push bc
    call wait_vsync
    pop bc
    dec bc
    ld a, b
    or a, c
    jr nz, waku_loop
    ret

poll_keys:
    ; Loop across all 7 keypad groups (KB_G1..KB_G7, stride 2 bytes)
    ld hl, KB_G1
    ld de, cur_g1
    ld ix, edge_g1
    ld b, 7
pk_loop:
    ld a, (de)
    cpl
    ld c, a
    ld a, (hl)
    ld (de), a
    and a, c
    ld (ix), a
    inc hl
    inc hl
    inc de
    inc ix
    djnz pk_loop
    ret

; ============================================================================
; 16-bit RGB565 Direct VRAM Graphics Engine
; ============================================================================
clear_screen:
    ld hl, VRAM_ADDR
    ld (hl), e
    inc hl
    ld (hl), d
    ld hl, VRAM_ADDR
    ld de, VRAM_ADDR + 2
    ld bc, VRAM_BYTES_M2
    ldir
    ret

vram_xy:
    add hl, hl
    push de
    ex de, hl
    ld b, a
    ld c, 20
    mlt bc
    ld hl, 0
    add hl, bc
    add hl, hl
    add hl, hl
    add hl, hl
    add hl, hl
    add hl, hl
    add hl, de
    ld de, VRAM_ADDR
    add hl, de
    pop de
    ret

; Helper: set (rect_x, rect_y, rect_w, rect_h) from HL=x, A=y, BC=w, E_h via stack/regs
; Direct fill_rect uses (rect_x, rect_y, rect_w, rect_h) and color DE
fill_rect:
    ld hl, (rect_x)
    ld a, (rect_y)
    call vram_xy
    ld a, (rect_h)
    ld c, a
fr_row:
    push hl
    push bc
    ld bc, (rect_w)
fr_px:
    ld (hl), e
    inc hl
    ld (hl), d
    inc hl
    dec bc
    ld a, b
    or a, c
    jr nz, fr_px
    pop bc
    pop hl
    push de
    ld de, 640
    add hl, de
    pop de
    dec c
    jr nz, fr_row
    ret

; Draw bordered box: reads 6 bytes at (IX): dw x, db y, dw w, db h, border DE, fill BC
; Kept simple via draw_framed_box: (rect_x, rect_y, rect_w, rect_h), outer DE, inner COL_PANEL/BANNER
draw_modal_frame:
    ; Input: A = top Y, B = outer H, DE = outer 2px border color (X=60, W=200)
    push af
    push bc
    ld hl, 60
    ld (rect_x), hl
    ld (rect_y), a
    ld hl, 200
    ld (rect_w), hl
    ld a, b
    ld (rect_h), a
    call fill_rect
    pop bc
    pop af

    add a, 2
    ld (rect_y), a
    ld a, b
    sub a, 4
    ld (rect_h), a
    ld hl, 62
    ld (rect_x), hl
    ld hl, 196
    ld (rect_w), hl
    ld de, COL_BANNER_BG
    call fill_rect
    ret

; Draw a single 11x11 cell at pixel (HL=px, A=py), C = color index (1..8, 8=dimmed hold)
draw_bevel_tile:
    ld (tile_px), hl
    ld (tile_py), a
    ld a, c
    dec a
    add a, a
    add a, a
    ld hl, piece_colors
    ld de, 0
    ld e, a
    add hl, de
    ld e, (hl)
    inc hl
    ld d, (hl)
    inc hl
    ld c, (hl)
    inc hl
    ld b, (hl)
    push de

    ld de, 0
    ld e, c
    ld d, b
    ld hl, (tile_px)
    ld (rect_x), hl
    ld a, (tile_py)
    ld (rect_y), a
    ld hl, 10
    ld (rect_w), hl
    ld a, 10
    ld (rect_h), a
    call fill_rect

    pop de
    ld hl, (tile_px)
    inc hl
    ld (rect_x), hl
    ld a, (tile_py)
    inc a
    ld (rect_y), a
    ld hl, 9
    ld (rect_w), hl
    ld a, 9
    ld (rect_h), a
    call fill_rect
    ret

draw_ghost_tile:
    ld (tile_px), hl
    ld (tile_py), a
    ld a, c
    dec a
    add a, a
    add a, a
    ld hl, piece_colors
    ld de, 0
    ld e, a
    add hl, de
    ld e, (hl)
    inc hl
    ld d, (hl)

    ld hl, (tile_px)
    ld (rect_x), hl
    ld a, (tile_py)
    ld (rect_y), a
    ld hl, 10
    ld (rect_w), hl
    ld a, 1
    ld (rect_h), a
    call fill_rect

    ld a, (tile_py)
    add a, 9
    ld (rect_y), a
    call fill_rect

    ld hl, (tile_px)
    ld (rect_x), hl
    ld a, (tile_py)
    ld (rect_y), a
    ld hl, 1
    ld (rect_w), hl
    ld a, 10
    ld (rect_h), a
    call fill_rect

    ld hl, (tile_px)
    ld bc, 9
    add hl, bc
    ld (rect_x), hl
    call fill_rect
    ret

; Draw empty 10x20 grid well (used behind Main Menu, Controls, and Pause)
draw_empty_well:
    ld hl, render_buf
    ld b, 200
    xor a, a
dew_clr:
    ld (hl), a
    inc hl
    djnz dew_clr
    jp rasterize_render_buf

draw_well:
    ld hl, board
    ld de, render_buf
    ld bc, 200
    ldir

    ; Overlay ghost piece
    ld a, (piece_type)
    ld d, a
    ld a, (piece_rot)
    ld e, a
    call get_piece_mask
    ld c, 0
dw_ghost_lp:
    bit 0, e
    jr z, dw_ghost_nxt
    ld a, c
    rrca
    rrca
    and a, 3
    ld b, a
    ld a, (ghost_y)
    add a, b
    bit 7, a
    jr nz, dw_ghost_nxt
    cp a, 20
    jr nc, dw_ghost_nxt
    ld h, a
    ld l, 10
    mlt hl
    ld a, c
    and a, 3
    ld b, a
    ld a, (piece_x)
    add a, b
    push de
    ld de, 0
    ld e, a
    add hl, de
    ld de, render_buf
    add hl, de
    ld a, (hl)
    or a, a
    jr nz, dw_ghost_skip
    ld a, (piece_type)
    inc a
    or a, 080h
    ld (hl), a
dw_ghost_skip:
    pop de
dw_ghost_nxt:
    srl d
    rr e
    inc c
    ld a, c
    cp a, 16
    jr c, dw_ghost_lp

    ; Overlay active piece
    ld a, (piece_type)
    ld d, a
    ld a, (piece_rot)
    ld e, a
    call get_piece_mask
    ld c, 0
dw_act_lp:
    bit 0, e
    jr z, dw_act_nxt
    ld a, c
    rrca
    rrca
    and a, 3
    ld b, a
    ld a, (piece_y)
    add a, b
    bit 7, a
    jr nz, dw_act_nxt
    cp a, 20
    jr nc, dw_act_nxt
    ld h, a
    ld l, 10
    mlt hl
    ld a, c
    and a, 3
    ld b, a
    ld a, (piece_x)
    add a, b
    push de
    ld de, 0
    ld e, a
    add hl, de
    ld de, render_buf
    add hl, de
    ld a, (piece_type)
    inc a
    ld (hl), a
    pop de
dw_act_nxt:
    srl d
    rr e
    inc c
    ld a, c
    cp a, 16
    jr c, dw_act_lp

rasterize_render_buf:
    ld hl, render_buf
    ld (dw_ptr), hl
    ld a, WELL_Y
    ld (dw_py), a
    ld b, 20
dw_row_lp:
    push bc
    ld hl, WELL_X
    ld (dw_px), hl
    ld b, 10
dw_col_lp:
    push bc
    ld hl, (dw_ptr)
    ld a, (hl)
    inc hl
    ld (dw_ptr), hl
    or a, a
    jr nz, dw_non_empty

    ld hl, (dw_px)
    ld (rect_x), hl
    ld a, (dw_py)
    ld (rect_y), a
    ld hl, 10
    ld (rect_w), hl
    ld a, 10
    ld (rect_h), a
    ld de, COL_WELL
    call fill_rect

    ld hl, (dw_px)
    ld bc, 4
    add hl, bc
    ld (rect_x), hl
    ld a, (dw_py)
    add a, 4
    ld (rect_y), a
    ld hl, 2
    ld (rect_w), hl
    ld a, 2
    ld (rect_h), a
    ld de, COL_DOT
    call fill_rect
    jr dw_cell_done

dw_non_empty:
    bit 7, a
    jr nz, dw_is_ghost
    ld c, a
    ld hl, (dw_px)
    ld a, (dw_py)
    call draw_bevel_tile
    jr dw_cell_done

dw_is_ghost:
    and a, 07Fh
    push af
    ld hl, (dw_px)
    ld (rect_x), hl
    ld a, (dw_py)
    ld (rect_y), a
    ld hl, 10
    ld (rect_w), hl
    ld a, 10
    ld (rect_h), a
    ld de, COL_WELL
    call fill_rect
    pop af
    ld c, a
    ld hl, (dw_px)
    ld a, (dw_py)
    call draw_ghost_tile

dw_cell_done:
    ld hl, (dw_px)
    ld bc, 11
    add hl, bc
    ld (dw_px), hl
    pop bc
    dec b
    jp nz, dw_col_lp

    ld a, (dw_py)
    add a, 11
    ld (dw_py), a
    pop bc
    dec b
    jp nz, dw_row_lp
    ret

; ============================================================================
; Shared Preview Box Renderer (Used for BOTH Left HOLD and Right NEXT!)
; ============================================================================

; Input: HL = box inner X, A = box inner Y, D = piece_type (0..6 or 0xFF=empty), E = color_idx (1..8)
draw_preview_box:
    ld (prev_bx), hl
    ld (prev_by), a
    push de

    ; 1px Steel outer border (X-1, Y-1, 52, 44)
    dec hl
    ld (rect_x), hl
    dec a
    ld (rect_y), a
    ld hl, 52
    ld (rect_w), hl
    ld a, 44
    ld (rect_h), a
    ld de, COL_BORDER
    call fill_rect

    ; Inner dark well fill (X, Y, 50, 42)
    ld hl, (prev_bx)
    ld (rect_x), hl
    ld a, (prev_by)
    ld (rect_y), a
    ld hl, 50
    ld (rect_w), hl
    ld a, 42
    ld (rect_h), a
    ld de, COL_WELL
    call fill_rect

    pop de
    ld a, d
    cp a, 0FFh
    ret z                           ; Empty Hold slot -> done!

    ld a, e
    ld (prev_col), a
    ld e, 0
    call get_piece_mask             ; DE = 16-bit mask for piece D, rot 0
    ld a, e
    and a, 00Fh
    jr nz, dpb_ready
    ld b, 4
dpb_shf:
    srl d
    rr e
    djnz dpb_shf
dpb_ready:
    ld c, 0
dpb_lp:
    bit 0, e
    jr z, dpb_nxt
    push bc
    push de
    ; px = prev_bx + 3 + (c & 3) * 11
    ld a, c
    and a, 3
    ld b, a
    ld c, 11
    mlt bc
    ld hl, (prev_bx)
    inc hl
    inc hl
    inc hl
    add hl, bc
    pop de
    pop bc
    push bc
    push de
    push hl
    ; py = prev_by + 10 + (c >> 2) * 11
    ld a, c
    rrca
    rrca
    and a, 3
    ld b, a
    ld c, 11
    mlt bc
    ld a, (prev_by)
    add a, 10
    add a, c
    ld b, a
    ld a, (prev_col)
    ld c, a
    pop hl
    ld a, b
    call draw_bevel_tile
    pop de
    pop bc
dpb_nxt:
    srl d
    rr e
    inc c
    ld a, c
    cp a, 16
    jr c, dpb_lp
    ret

draw_hold_box:
    ld a, (hold_type)
    ld d, a
    cp a, 0FFh
    jr z, dhb_go
    ; If hold_used != 0, render dimmed steel-gray color index 8, else piece color (hold_type + 1)
    ld a, (hold_used)
    or a, a
    jr z, dhb_bright
    ld e, 8
    jr dhb_go
dhb_bright:
    ld a, d
    inc a
    ld e, a
dhb_go:
    ld hl, 26
    ld a, 104
    jp draw_preview_box

; ============================================================================
; Static UI Chrome, HUD, Main Menu & Controls Modals
; ============================================================================
draw_static_ui:
    ld de, COL_BG
    call clear_screen

    ; Center well border + inner fill
    ld hl, 103
    ld (rect_x), hl
    ld a, 8
    ld (rect_y), a
    ld hl, 114
    ld (rect_w), hl
    ld a, 224
    ld (rect_h), a
    ld de, COL_BORDER
    call fill_rect

    ld hl, 105
    ld (rect_x), hl
    ld a, 10
    ld (rect_y), a
    ld hl, 110
    ld (rect_w), hl
    ld a, 220
    ld (rect_h), a
    ld de, COL_WELL
    call fill_rect

    ; Left HUD card (6, 8, 91, 224)
    ld hl, 6
    ld (rect_x), hl
    ld a, 8
    ld (rect_y), a
    ld hl, 91
    ld (rect_w), hl
    ld a, 224
    ld (rect_h), a
    ld de, COL_BORDER
    call fill_rect

    ld hl, 7
    ld (rect_x), hl
    ld a, 9
    ld (rect_y), a
    ld hl, 89
    ld (rect_w), hl
    ld a, 222
    ld (rect_h), a
    ld de, COL_PANEL
    call fill_rect

    ; Right HUD card (223, 8, 91, 224)
    ld hl, 223
    ld (rect_x), hl
    ld a, 8
    ld (rect_y), a
    ld hl, 91
    ld (rect_w), hl
    ld a, 224
    ld (rect_h), a
    ld de, COL_BORDER
    call fill_rect

    ld hl, 224
    ld (rect_x), hl
    ld a, 9
    ld (rect_y), a
    ld hl, 89
    ld (rect_w), hl
    ld a, 222
    ld (rect_h), a
    ld de, COL_PANEL
    call fill_rect

    ; Render all static Left & Right HUD labels from compact descriptor table
    ld hl, tbl_static_txt
    call draw_text_table
    ret

draw_hud:
    ; Score (6 digits, 2x)
    ld hl, 230
    ld (rect_x), hl
    ld a, 32
    ld (rect_y), a
    ld hl, 78
    ld (rect_w), hl
    ld a, 20
    ld (rect_h), a
    ld de, COL_PANEL
    call fill_rect

    ld hl, (score_val)
    ld b, 6
    call format_u24
    ld hl, 232
    ld (txt_x), hl
    ld a, 33
    ld (txt_y), a
    ld a, 2
    ld (txt_scale), a
    ld de, COL_WHITE
    ld (txt_color), de
    ld hl, num_buf
    call draw_string

    ; Lines (4 digits, 2x)
    ld hl, 230
    ld (rect_x), hl
    ld a, 82
    ld (rect_y), a
    ld hl, 78
    ld (rect_w), hl
    ld a, 20
    ld (rect_h), a
    ld de, COL_PANEL
    call fill_rect

    ld hl, (lines_val)
    ld b, 4
    call format_u24
    ld hl, 232
    ld (txt_x), hl
    ld a, 83
    ld (txt_y), a
    ld a, 2
    ld (txt_scale), a
    ld de, COL_WHITE
    ld (txt_color), de
    ld hl, num_buf
    call draw_string

    ; Level (2 digits, 2x)
    ld hl, 230
    ld (rect_x), hl
    ld a, 132
    ld (rect_y), a
    ld hl, 78
    ld (rect_w), hl
    ld a, 20
    ld (rect_h), a
    ld de, COL_PANEL
    call fill_rect

    ld hl, 0
    ld a, (cur_level)
    ld l, a
    ld b, 2
    call format_u24
    ld hl, 232
    ld (txt_x), hl
    ld a, 133
    ld (txt_y), a
    ld a, 2
    ld (txt_scale), a
    ld de, COL_WHITE
    ld (txt_color), de
    ld hl, num_buf
    call draw_string

    ; Right panel NEXT preview box at (244, 179)
    ld a, (next_type)
    ld d, a
    inc a
    ld e, a
    ld hl, 244
    ld a, 179
    jp draw_preview_box

draw_menu_modal:
    ld a, 54
    ld b, 132
    ld de, COL_GOLD
    call draw_modal_frame
    ld hl, tbl_menu_hdr
    call draw_text_table
    jp draw_menu_items

draw_menu_items:
    ; Update 2-digit speed level inside str_m_lvl ("LEVEL: < XX >")
    ld hl, 0
    ld a, (start_level)
    ld l, a
    ld b, 2
    call format_u24
    ld a, (num_buf)
    ld (str_m_lvl + 9), a
    ld a, (num_buf + 1)
    ld (str_m_lvl + 10), a

    ; Clear menu options area inside modal (106, 92, 110, 76)
    ld hl, 106
    ld (rect_x), hl
    ld a, 92
    ld (rect_y), a
    ld hl, 110
    ld (rect_w), hl
    ld a, 76
    ld (rect_h), a
    ld de, COL_BANNER_BG
    call fill_rect

    ld a, 1
    ld (txt_scale), a

    ; Item 0: PLAY (y=96)
    ld b, 0
    ld a, 96
    ld hl, str_m_play
    call draw_one_menu_opt

    ; Item 1: LEVEL: < XX > (y=114)
    ld b, 1
    ld a, 114
    ld hl, str_m_lvl
    call draw_one_menu_opt

    ; Item 2: CONTROLS (y=132)
    ld b, 2
    ld a, 132
    ld hl, str_m_ctrl
    call draw_one_menu_opt

    ; Item 3: LEAVE (y=150)
    ld b, 3
    ld a, 150
    ld hl, str_m_leave
    jp draw_one_menu_opt

; Input: B = index, A = y, HL = string
draw_one_menu_opt:
    ld (txt_y), a
    push hl
    ld a, (menu_sel)
    cp a, b
    jr nz, domo_unsel

    ; Selected: gold '>' cursor at X=110 + gold label at X=122
    ld de, COL_GOLD
    ld (txt_color), de
    ld hl, 110
    ld (txt_x), hl
    ld a, 03Eh                      ; '>'
    call draw_char
    ld de, COL_GOLD
    jr domo_lbl

domo_unsel:
    ld de, COL_WHITE
domo_lbl:
    ld (txt_color), de
    ld hl, 122
    ld (txt_x), hl
    pop hl
    jp draw_string

draw_controls_modal:
    ld a, 32
    ld b, 176
    ld de, COL_BORDER
    call draw_modal_frame
    ld hl, tbl_controls_txt
    jp draw_text_table

; ============================================================================
; Compact Table-Driven Text Renderer, Decimal Formatter & 5x7 Font Engine
; ============================================================================

; Table entry format:
;   DW x (0xFFFF = end of table)
;   DB y, scale
;   DW color16
;   DB "STRING", 0
draw_text_table:
    ld e, (hl)
    inc hl
    ld d, (hl)
    inc hl
    ld a, d
    and a, e
    cp a, 0FFh
    ret z                           ; 0xFFFF sentinel -> done!

    ; Zero-extend 16-bit X in DE into 24-bit txt_x
    push hl
    ld hl, 0
    ld l, e
    ld h, d
    ld (txt_x), hl
    pop hl

    ld a, (hl)
    inc hl
    ld (txt_y), a
    ld a, (hl)
    inc hl
    ld (txt_scale), a

    ld e, (hl)
    inc hl
    ld d, (hl)
    inc hl
    ld (txt_color), de              ; upper byte ignored by fill_rect (uses E, D)

    call draw_string                ; advances HL to terminating 0 byte!
    inc hl                          ; step past 0 byte to next entry
    jr draw_text_table

format_u24:
    ld de, 0
    ld e, b
    push hl
    ld hl, num_buf
    add hl, de
    ld (hl), 0
    ex de, hl
    pop hl
fu_digit_lp:
    dec de
    push bc
    push de
    call div24_by_10
    pop de
    pop bc
    add a, 030h
    ld (de), a
    djnz fu_digit_lp
    ret

div24_by_10:
    ld b, 24
    xor a, a
d10_lp:
    add hl, hl
    rla
    cp a, 10
    jr c, d10_skip
    sub a, 10
    inc l
d10_skip:
    djnz d10_lp
    ret

; Draw null-terminated string at HL; leaves HL pointing to the null byte
draw_string:
    ld a, (hl)
    or a, a
    ret z
    push hl
    call draw_char
    ld a, (txt_scale)
    ld b, a
    ld c, 6
    mlt bc
    ld hl, (txt_x)
    add hl, bc
    ld (txt_x), hl
    pop hl
    inc hl
    jr draw_string

draw_char:
    sub a, 020h
    ret c
    cp a, 59
    ret nc
    ld b, a
    ld c, 7
    mlt bc
    ld hl, font_5x7
    add hl, bc

    ld a, (txt_y)
    ld (dc_cur_y), a
    ld b, 7
dc_row_lp:
    push bc
    ld c, (hl)
    inc hl
    push hl

    ld hl, (txt_x)
    ld (dc_cur_x), hl
    ld b, 5
dc_col_lp:
    push bc
    bit 4, c
    jr z, dc_skip_px
    ld hl, (dc_cur_x)
    ld (rect_x), hl
    ld a, (dc_cur_y)
    ld (rect_y), a
    ld hl, 0
    ld a, (txt_scale)
    ld l, a
    ld (rect_w), hl
    ld (rect_h), a
    ld de, (txt_color)
    call fill_rect
dc_skip_px:
    ld hl, (dc_cur_x)
    ld de, 0
    ld a, (txt_scale)
    ld e, a
    add hl, de
    ld (dc_cur_x), hl
    pop bc
    sla c
    djnz dc_col_lp

    ld a, (txt_scale)
    ld c, a
    ld a, (dc_cur_y)
    add a, c
    ld (dc_cur_y), a

    pop hl
    pop bc
    djnz dc_row_lp
    ret

; ============================================================================
; Read-Only Game Data & Packed UI Descriptor Tables
; ============================================================================

; Unbiased rejection ceilings for modulo B in 2..7: 256 - (256 mod B)
; B=2->256(0 wraps, handled via 254/256: wait 256->use 254 for 2? No: 256 mod 2 = 0 so ALL 0..255 are unbiased -> limit 0FFh+1 -> store 254? Better: B=2 -> 254 is exact multiple 127*2!)
mod_limits:
    DB 254, 255, 252, 255, 252, 252 ; B = 2(127*2), 3(85*3), 4(63*4), 5(51*5), 6(42*6), 7(36*7)

; 7 Tetrominoes x 4 rotations (I, Z, S, J, L, T, O)
piece_masks:
    DW 000F0h, 02222h, 000F0h, 02222h   ; I
    DW 00630h, 00264h, 00630h, 00264h   ; Z
    DW 006C0h, 00462h, 006C0h, 00462h   ; S
    DW 00071h, 00226h, 00470h, 00322h   ; J
    DW 000E8h, 00C44h, 002E0h, 00446h   ; L
    DW 00072h, 00262h, 00270h, 00232h   ; T
    DW 00066h, 00066h, 00066h, 00066h   ; O

; RGB565 pairs: (main_color, highlight_color) for 1..7 + 8 (dimmed spent-Hold steel)
piece_colors:
    DW 006FFh, 09FFFh                   ; 1: I - Cyan
    DW 0F986h, 0FCD3h                   ; 2: Z - Red
    DW 02688h, 09772h                   ; 3: S - Green
    DW 02B5Fh, 09DDFh                   ; 4: J - Blue
    DW 0FC62h, 0FE51h                   ; 5: L - Orange
    DW 0B23Eh, 0DD9Fh                   ; 6: T - Purple
    DW 0F6E4h, 0FFF2h                   ; 7: O - Yellow
    DW 052AAh, 08430h                   ; 8: Dimmed Hold (spent until next lock)

kick_offsets:
    DB 0, 0FFh, 1, 0FEh, 2

; 20-Level Arcade Speed Curve (frames per row drop at 60 FPS, Levels 1..20)
grav_table:
    DB 45, 36, 28, 22, 17, 13, 10, 8, 6, 5, 4, 3, 2, 2, 1, 1, 1, 1, 1, 1

line_pts_tbl:
    DW 0, 40, 100, 300, 1200

; Packed Static HUD Text Table ("TI" 2x + smaller "TRI" 1x + "CE" 2x)
tbl_static_txt:
    DW 19
    DB 18, 2
    DW COL_GOLD
    DB "TI", 0

    DW 43
    DB 25, 1
    DW COL_GOLD
    DB "TRI", 0

    DW 62
    DB 18, 2
    DW COL_GOLD
    DB "CE", 0

    DW 24
    DB 42, 1
    DW COL_WHITE
    DB "TI-82 AEP", 0

    DW 27
    DB 54, 1
    DW COL_GRAY
    DB "EZ80 ASM", 0

    DW 39
    DB 88, 1
    DW COL_GOLD
    DB "HOLD", 0

    DW 29
    DB 160, 1
    DW COL_GRAY
    DB "MODE / 8", 0

    DW 232
    DB 18, 1
    DW COL_GOLD
    DB "SCORE", 0

    DW 232
    DB 68, 1
    DW COL_GOLD
    DB "LINES", 0

    DW 232
    DB 118, 1
    DW COL_GOLD
    DB "LEVEL", 0

    DW 232
    DB 164, 1
    DW COL_GOLD
    DB "NEXT", 0

    DW 0FFFFh

; Main Menu Modal Header Table ("TI" 2x + smaller "TRI" 1x + "CE" 2x)
tbl_menu_hdr:
    DW 127
    DB 66, 2
    DW COL_GOLD
    DB "TI", 0

    DW 151
    DB 73, 1
    DW COL_GOLD
    DB "TRI", 0

    DW 170
    DB 66, 2
    DW COL_GOLD
    DB "CE", 0
    DW 0FFFFh

str_m_play:     DB "PLAY", 0
str_m_ctrl:     DB "CONTROLS", 0
str_m_leave:    DB "LEAVE", 0

; Controls Modal Text Table
tbl_controls_txt:
    DW 113
    DB 42, 2
    DW COL_GOLD
    DB "CONTROLS", 0

    DW 82
    DB 68, 1
    DW COL_WHITE
    DB "L/R, 4/6  : MOVE", 0

    DW 82
    DB 82, 1
    DW COL_WHITE
    DB "2ND / 9   : ROTATE CW", 0

    DW 82
    DB 96, 1
    DW COL_WHITE
    DB "ALPHA / 7 : ROTATE CCW", 0

    DW 82
    DB 110, 1
    DW COL_WHITE
    DB "DOWN / 2  : SOFT DROP", 0

    DW 82
    DB 124, 1
    DW COL_WHITE
    DB "UP / 5    : HARD DROP", 0

    DW 82
    DB 138, 1
    DW COL_WHITE
    DB "MODE / 8  : HOLD", 0

    DW 82
    DB 152, 1
    DW COL_WHITE
    DB "MATH / 0  : PAUSE", 0

    DW 82
    DB 166, 1
    DW COL_WHITE
    DB "ANNUL     : LEAVE", 0

    DW 100
    DB 188, 1
    DW COL_GOLD
    DB "ENTR/ANNUL: BACK", 0

    DW 0FFFFh

; Pause Modal Text Table
tbl_pause_txt:
    DW 125
    DB 92, 2
    DW COL_GOLD
    DB "PAUSED", 0

    DW 91
    DB 120, 1
    DW COL_WHITE
    DB "MATH / 0 / ENTR: RESUME", 0

    DW 124
    DB 136, 1
    DW COL_GRAY
    DB "ANNUL: LEAVE", 0

    DW 0FFFFh

; Game Over Modal Text Table
tbl_gameover_txt:
    DW 107
    DB 92, 2
    DW COL_GOLD
    DB "GAME OVER", 0

    DW 112
    DB 120, 1
    DW COL_WHITE
    DB "ENTR: PLAY AGAIN", 0

    DW 124
    DB 136, 1
    DW COL_GRAY
    DB "ANNUL: LEAVE", 0

    DW 0FFFFh

; 5x7 Bitmap Font for ASCII 0x20 (' ') through 0x5A ('Z') - 59 glyphs x 7 bytes
font_5x7:
    DB 000h,000h,000h,000h,000h,000h,000h ; ' '
    DB 004h,004h,004h,004h,004h,000h,004h ; '!'
    DB 00Ah,00Ah,000h,000h,000h,000h,000h ; '"'
    DB 00Ah,01Fh,00Ah,00Ah,01Fh,00Ah,000h ; '#'
    DB 004h,00Fh,014h,00Eh,005h,01Eh,004h ; '$'
    DB 018h,019h,002h,004h,008h,013h,003h ; '%'
    DB 00Ch,012h,014h,008h,015h,012h,00Dh ; '&'
    DB 004h,004h,000h,000h,000h,000h,000h ; '''
    DB 002h,004h,008h,008h,008h,004h,002h ; '('
    DB 008h,004h,002h,002h,002h,004h,008h ; ')'
    DB 000h,004h,015h,00Eh,015h,004h,000h ; '*'
    DB 000h,004h,004h,01Fh,004h,004h,000h ; '+'
    DB 000h,000h,000h,000h,004h,004h,008h ; ','
    DB 000h,000h,000h,01Fh,000h,000h,000h ; '-'
    DB 000h,000h,000h,000h,000h,004h,004h ; '.'
    DB 001h,002h,002h,004h,008h,008h,010h ; '/'
    DB 00Eh,011h,013h,015h,019h,011h,00Eh ; '0'
    DB 004h,00Ch,004h,004h,004h,004h,00Eh ; '1'
    DB 00Eh,011h,001h,006h,008h,010h,01Fh ; '2'
    DB 01Fh,002h,004h,006h,001h,011h,00Eh ; '3'
    DB 002h,006h,00Ah,012h,01Fh,002h,002h ; '4'
    DB 01Fh,010h,01Eh,001h,001h,011h,00Eh ; '5'
    DB 006h,008h,010h,01Eh,011h,011h,00Eh ; '6'
    DB 01Fh,001h,002h,004h,008h,008h,008h ; '7'
    DB 00Eh,011h,011h,00Eh,011h,011h,00Eh ; '8'
    DB 00Eh,011h,011h,00Fh,001h,002h,00Ch ; '9'
    DB 000h,004h,004h,000h,004h,004h,000h ; ':'
    DB 000h,004h,000h,000h,004h,004h,008h ; ';'
    DB 002h,004h,008h,010h,008h,004h,002h ; '<'
    DB 000h,000h,01Fh,000h,01Fh,000h,000h ; '='
    DB 008h,004h,002h,001h,002h,004h,008h ; '>'
    DB 00Eh,011h,001h,002h,004h,000h,004h ; '?'
    DB 00Eh,011h,017h,015h,017h,010h,00Eh ; '@'
    DB 00Eh,011h,011h,01Fh,011h,011h,011h ; 'A'
    DB 01Eh,011h,011h,01Eh,011h,011h,01Eh ; 'B'
    DB 00Eh,011h,010h,010h,010h,011h,00Eh ; 'C'
    DB 01Ch,012h,011h,011h,011h,012h,01Ch ; 'D'
    DB 01Fh,010h,010h,01Eh,010h,010h,01Fh ; 'E'
    DB 01Fh,010h,010h,01Eh,010h,010h,010h ; 'F'
    DB 00Eh,011h,010h,017h,011h,011h,00Fh ; 'G'
    DB 011h,011h,011h,01Fh,011h,011h,011h ; 'H'
    DB 00Eh,004h,004h,004h,004h,004h,00Eh ; 'I'
    DB 007h,002h,002h,002h,002h,012h,00Ch ; 'J'
    DB 011h,012h,014h,018h,014h,012h,011h ; 'K'
    DB 010h,010h,010h,010h,010h,010h,01Fh ; 'L'
    DB 011h,01Bh,015h,015h,011h,011h,011h ; 'M'
    DB 011h,019h,015h,013h,011h,011h,011h ; 'N'
    DB 00Eh,011h,011h,011h,011h,011h,00Eh ; 'O'
    DB 01Eh,011h,011h,01Eh,010h,010h,010h ; 'P'
    DB 00Eh,011h,011h,011h,015h,012h,00Dh ; 'Q'
    DB 01Eh,011h,011h,01Eh,014h,012h,011h ; 'R'
    DB 00Fh,010h,010h,00Eh,001h,001h,01Eh ; 'S'
    DB 01Fh,004h,004h,004h,004h,004h,004h ; 'T'
    DB 011h,011h,011h,011h,011h,011h,00Eh ; 'U'
    DB 011h,011h,011h,011h,011h,00Ah,004h ; 'V'
    DB 011h,011h,011h,015h,015h,01Bh,011h ; 'W'
    DB 011h,011h,00Ah,004h,00Ah,011h,011h ; 'X'
    DB 011h,011h,00Ah,004h,004h,004h,004h ; 'Y'
    DB 01Fh,001h,002h,004h,008h,010h,01Fh ; 'Z'

; ============================================================================
; In-Image Pre-Allocated Variables & Buffers (Zero Wild Bytes!)
; ============================================================================
saved_kb_cfg:   DB 0
menu_sel:       DB 0
start_level:    DB 1
str_m_lvl:      DB "LEVEL: < 01 >", 0

rng32:          DB 0F5h, 079h, 02Bh, 06Dh
rng_tmp:        DS 4
entropy_cnt:    DL 013579h
frame_cnt:      DL 0

score_val:      DL 0
lines_val:      DL 0
cur_level:      DB 1
game_over:      DB 0
dirty_well:     DB 0

piece_type:     DB 0
next_type:      DB 0
hold_type:      DB 0FFh
hold_used:      DB 0
piece_rot:      DB 0
cand_rot:       DB 0
piece_x:        DB 3
piece_y:        DB 0
ghost_y:        DB 0

grav_timer:     DB 0
lock_timer:     DB 0
lock_resets:    DB 0
das_dir:        DB 0
das_timer:      DB 0
cleared_cnt:    DB 0

bag_idx:        DB 7
bag_buf:        DS 7

cur_g1:         DB 0
cur_g2:         DB 0
cur_g3:         DB 0
cur_g4:         DB 0
cur_g5:         DB 0
cur_g6:         DB 0
cur_g7:         DB 0

edge_g1:        DB 0
edge_g2:        DB 0
edge_g3:        DB 0
edge_g4:        DB 0
edge_g5:        DB 0
edge_g6:        DB 0
edge_g7:        DB 0

cc_x:           DL 0
cc_cx:          DB 0

rect_x:         DL 0
rect_y:         DB 0
rect_w:         DL 0
rect_h:         DB 0

tile_px:        DL 0
tile_py:        DB 0

prev_bx:        DL 0
prev_by:        DB 0
prev_col:       DB 0

dw_ptr:         DL 0
dw_px:          DL 0
dw_py:          DB 0

txt_x:          DL 0
txt_y:          DB 0
txt_scale:      DB 1
txt_color:      DL 0FFFFh
dc_cur_x:       DL 0
dc_cur_y:       DB 0

num_buf:        DS 8
board:          DS 200
render_buf:     DS 200
