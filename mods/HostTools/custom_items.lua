-- Your own item code. Each function below can be used by an item.
-- The steps are in HOW_TO_MAKE_ITEMS.txt, in this same folder.
--
--   player = who used the item      pawn = their character in the match
--   amount = the number you typed on the item      OX = helper functions
--
-- End a function with  return false  if it didn't work: the player then keeps the item.

local Items = {}

-- throws the player into the air. amount = how hard (1200 is a big jump)
function Items.SuperJump(player, pawn, amount, OX)
    pawn:LaunchCharacter({ X = 0, Y = 0, Z = amount }, false, true)
    return true
end

return Items
